//! Pi 1.4.0's settings selector: the settings it lists, the ones pz acts on,
//! and how a change is written to the profile's settings.json.
//!
//! The list is pi's own (`modes/interactive/components/settings-selector.js`,
//! pi 1.4.0): 33 settings, in pi's order, with pi's labels and descriptions.
//! A setting pz acts on is editable in the selector, and its change is
//! written to the profile's settings.json the way pi writes it. A setting pz
//! has no equivalent for is shown read-only, and says so in its value
//! column.
//!
//! Which settings pz acts on is the rule of `config.pi_settings_keys`: pz
//! acts on a key when that list says pz acts on it, and on the keys of a
//! block it acts on. A key pz's list does not have - one of pi 1.4.0's newer
//! keys - is not acted on, and the row says why.
//!
//! Only `editorPaddingX` and `terminal.showTerminalProgress` are save-only.
//! These rows cycle Pi's choices and persist them for Pi's renderer.
//!
//! The file that is written is always the settings file of the selected
//! profile (`Profile.settings_path`). A run without a profile has no
//! settings file of pi's, and never writes one: the settings of a real
//! `~/.pi` are not pz's to change.

const std = @import("std");
const config = @import("config.zig");
const iog = @import("iog");
pub const QueueMode = @import("pi_queue_modes.zig").Mode;

/// The text a read-only row shows in the value column.
pub const unsupported_value = "(not supported in pz)";
const model_levels_help = "Profile only. Edit modelThinkingLevels in settings.json for Pi RPC.";

/// How a value is written to the settings file.
pub const Json = enum {
    /// A boolean.
    boolean,
    /// A string.
    text,
    /// A number: the text of the row is the number.
    number,
    /// A positive line count or the literal string "auto".
    wheel_lines,
    /// A boolean, or the string "header" (pi's `quietStartup`).
    boolean_or_header,
    /// A number of milliseconds, written the way pi writes it: the number
    /// itself, or "disabled" for no timeout at all.
    milliseconds,
};

/// One setting of pi's selector.
pub const Row = struct {
    /// pi's id of the setting (`settings-selector.js`).
    id: []const u8,
    /// The label pi shows.
    label: []const u8,
    /// The description pi shows under the list.
    description: []const u8,
    /// The path of the key in pi's settings file: "enableSkillCommands",
    /// "compaction.enabled", "terminal.showImages".
    key: ?[]const u8,
    /// The values the row cycles through, in pi's order. Empty: pi opens a
    /// submenu for the setting, and there is nothing to cycle.
    values: []const []const u8,
    /// The value pi shows when the settings file does not set the key.
    fallback: []const u8,
    /// How the value is written to the settings file.
    json: Json,
    /// True when pi reads the key but pz does not (yet): the row shows pi's
    /// value and writes pi's key, and nothing of the run follows it.
    save_only: bool = false,
    /// How pi reads the value back (`core/settings-manager.js`).
    read: Read = .plain,
    /// Why pz does not act on the setting, when pz's key list has no reason
    /// for it: a key of pi 1.4.0 that pz's list predates.
    note: []const u8 = "",
    /// Why a setting the runtime reads cannot be changed as a scalar here.
    part_reason: []const u8 = "",
};

/// How pi turns a stored value back into the text of its selector.
pub const Read = enum {
    /// As written: a boolean, a string, or a number as its digits.
    plain,
    /// pi's `outputPad` getter: `0` stays `0`, every other value reads as
    /// pi's default `1` (`core/settings-manager.js:1105-1107`).
    output_pad,
    model_levels,
    queue_mode,
    scrollbar,
    wheel_lines,
};

/// The settings of the selector, in pi's order.
///
/// The order is the order of the items in `settings-selector.js`: the
/// settings of the run come first, then the ones of the terminal, then the
/// ones of the session. pz shows the list as pi shows it.
///
/// pi adds two rows of its own ("Show images" and "Image width") when the
/// terminal can show images. pz's list does not have them: both are keys of
/// pi's `terminal` block, and pz does not act on that block at all, so the
/// rows would only ever say that pz cannot change them. The list is the
/// same in every terminal, the way it is here.
pub const rows = [_]Row{
    .{
        .id = "autocompact",
        .label = "Auto-compact",
        .description = "Automatically compact context when it gets too large",
        .key = "compaction.enabled",
        .values = &.{ "true", "false" },
        .fallback = "true",
        .json = .boolean,
    },
    .{
        .id = "auto-resize-images",
        .label = "Auto-resize images",
        .description = "Resize large images to 2000x2000 max for better model compatibility",
        .key = "images.autoResize",
        .values = &.{ "true", "false" },
        .fallback = "true",
        .json = .boolean,
        // UX-39 / B6-FILE2: pi's own row (`Auto-resize images`, `values:
        // ["true", "false"]`, `currentValue: config.autoResizeImages`); the
        // resize of a prompt picture reads it (app/pi_image_settings.zig).
    },
    .{
        .id = "block-images",
        .label = "Block images",
        .description = "Prevent images from being sent to LLM providers",
        .key = "images.blockImages",
        .values = &.{ "true", "false" },
        .fallback = "false",
        .json = .boolean,
        // R-18: pi's own row (`settings-selector.js`,
        // `currentValue: config.blockImages`), and pz acts on the key now: the
        // request of a Pi-profile run drops the images of a user or tool-result
        // message (`core/sdk.js:161-190`, `core/loop.zig`). Pi's
        // `onBlockImagesChange` only writes the setting
        // (`modes/interactive/interactive-mode.js` `setBlockImages`), so there
        // is nothing else in the session to change: the SDK reads the value
        // again for every request (`core/sdk.js:165`), and so does pz.
    },
    .{
        .id = "skill-commands",
        .label = "Skill commands",
        .description = "Register skills as /skill:name commands",
        .key = "enableSkillCommands",
        .values = &.{ "true", "false" },
        .fallback = "true",
        .json = .boolean,
    },
    .{
        .id = "show-hardware-cursor",
        .label = "Show hardware cursor",
        .description = "Use the terminal cursor instead of Pi's drawn cursor",
        .key = "showHardwareCursor",
        .values = &.{ "true", "false" },
        .fallback = "false",
        .json = .boolean,
    },
    .{
        .id = "editor-padding",
        .label = "Editor padding",
        .description = "Horizontal padding for input editor (0-3)",
        .key = "editorPaddingX",
        .values = &.{ "0", "1", "2", "3" },
        .fallback = "0",
        .json = .number,
        // UX-39: `settings-selector.js` `currentValue: String(config.editorPaddingX)`.
        // Shown and saved; the editor's inset is still fixed
        // (`modes/tui/harness.zig` `drawEditor`).
        .save_only = true,
    },
    .{
        .id = "output-padding",
        .label = "Output padding",
        .description = "Horizontal padding for messages, tool output, and command output",
        .key = "outputPad",
        .values = &.{ "0", "1" },
        .fallback = "1",
        .json = .number,
        // UX-39: pi reads it back with `getOutputPad()`
        // (`core/settings-manager.js:1105-1107`: `0` stays `0`, every other
        // value is the default `1`). This controls shell output in PZ.
        .read = .output_pad,
    },
    .{
        .id = "autocomplete-max-visible",
        .label = "Autocomplete max items",
        .description = "Max visible items in autocomplete dropdown (3-20)",
        .key = "autocompleteMaxVisible",
        .values = &.{ "3", "5", "7", "10", "15", "20" },
        .fallback = "5",
        .json = .number,
    },
    .{
        .id = "clear-on-shrink",
        .label = "Clear on shrink",
        .description = "Clear empty rows when content shrinks (may cause flicker)",
        .key = "terminal.clearOnShrink",
        .values = &.{ "true", "false" },
        .fallback = "false",
        .json = .boolean,
    },
    .{
        .id = "terminal-progress",
        .label = "Terminal progress",
        .description = "Show OSC 9;4 progress indicators in the terminal tab bar",
        .key = "terminal.showTerminalProgress",
        .values = &.{ "true", "false" },
        .fallback = "false",
        .json = .boolean,
        // UX-39: pi 1.4.0 stores the key but emits no `OSC 9;4` sequence
        // anywhere (`git grep showTerminalProgress` in its dist finds only the
        // getter and the setter), so pz shows and saves it and writes no
        // progress escape either - which is pi's own screen.
        .save_only = true,
    },
    .{
        .id = "steering-mode",
        .label = "Steering mode",
        .description = "Enter while streaming queues steering messages. 'one-at-a-time': deliver one, wait for response. 'all': deliver all at once.",
        .key = "steeringMode",
        .read = .queue_mode,
        .values = &.{ "one-at-a-time", "all" },
        .fallback = "one-at-a-time",
        .json = .text,
    },
    .{
        .id = "follow-up-mode",
        .label = "Follow-up mode",
        .description = "Alt+Enter queues follow-up messages until agent stops. 'one-at-a-time': deliver one, wait for response. 'all': deliver all at once.",
        .key = "followUpMode",
        .read = .queue_mode,
        .values = &.{ "one-at-a-time", "all" },
        .fallback = "one-at-a-time",
        .json = .text,
    },
    .{
        .id = "transport",
        .label = "Transport",
        .description = "Preferred transport for providers that support multiple transports",
        .key = "transport",
        .values = &.{ "sse", "websocket", "websocket-cached", "auto" },
        .fallback = "auto",
        .json = .text,
    },
    .{
        .id = "share-destination",
        .label = "Session share destination",
        .description = "Where to upload sessions with /share (auto prefers Radius when authenticated, otherwise GitHub Gist)",
        .key = "sessionShareDestination",
        .values = &.{ "auto", "gist", "radius" },
        .fallback = "auto",
        .json = .text,
    },
    .{
        .id = "http-idle-timeout",
        .label = "HTTP idle timeout",
        .description = "Maximum idle gap while waiting for HTTP headers or body chunks. Disable for local models that pause longer than five minutes.",
        .key = "httpIdleTimeoutMs",
        .values = &.{ "30 sec", "1 min", "2 min", "5 min", "disabled" },
        .fallback = "5 min",
        .json = .milliseconds,
    },
    .{
        .id = "cache-warming-mode",
        .label = "Cache warming",
        .description = "off; streaming while the agent runs; idle also between runs while continuation stays profitable",
        .key = "cacheWarming",
        .values = &.{ "off", "streaming", "idle" },
        .fallback = "streaming",
        .json = .text,
    },
    .{
        .id = "hide-thinking",
        .label = "Hide thinking",
        .description = "Hide thinking blocks in assistant responses",
        .key = "hideThinkingBlock",
        .values = &.{ "true", "false" },
        .fallback = "false",
        .json = .boolean,
    },
    .{
        .id = "mermaid-rendering",
        .label = "Mermaid diagrams",
        .description = "Render Mermaid code blocks as Unicode diagrams",
        .key = "markdown.mermaid",
        .values = &.{ "off", "final", "streaming" },
        .fallback = "streaming",
        .json = .text,
    },
    .{
        .id = "cache-miss-notices",
        .label = "Cache miss notices",
        .description = "Show transcript notices for cache costs and provider recovery diagnostics",
        .key = "showCacheMissNotices",
        .values = &.{ "true", "false" },
        .fallback = "false",
        .json = .boolean,
    },
    .{
        .id = "collapse-changelog",
        .label = "Collapse changelog",
        .description = "Show condensed changelog after updates",
        .key = "collapseChangelog",
        .values = &.{ "true", "false" },
        .fallback = "false",
        .json = .boolean,
    },
    .{
        .id = "quiet-startup",
        .label = "Quiet startup",
        .description = "Disable verbose printing at startup (header: keep only the startup header)",
        .key = "quietStartup",
        .values = &.{ "true", "header", "false" },
        .fallback = "false",
        .json = .boolean_or_header,
    },
    .{
        .id = "install-telemetry",
        .label = "Install telemetry",
        .description = "Send an anonymous version/update ping after changelog-detected updates",
        .key = "enableInstallTelemetry",
        .values = &.{ "true", "false" },
        .fallback = "true",
        .json = .boolean,
    },
    .{
        .id = "default-project-trust",
        .label = "Default project trust",
        .description = "Fallback behavior when no extension or saved trust decision decides project trust",
        .key = "defaultProjectTrust",
        .values = &.{ "Ask", "Always trust", "Never trust" },
        .fallback = "Ask",
        .json = .text,
    },
    .{
        .id = "double-escape-action",
        .label = "Double-escape action",
        .description = "Action when pressing Escape twice with empty editor",
        .key = "doubleEscapeAction",
        .values = &.{ "tree", "fork", "none" },
        .fallback = "tree",
        .json = .text,
    },
    .{
        .id = "tree-filter-mode",
        .label = "Tree filter mode",
        .description = "Default filter when opening /tree",
        .key = "treeFilterMode",
        .values = &.{ "default", "no-tools", "user-only", "labeled-only", "all" },
        .fallback = "default",
        .json = .text,
    },
    .{
        .id = "warnings",
        .label = "Warnings",
        .description = "Enable or disable individual warnings",
        .key = "warnings.anthropicExtraUsage",
        // pi opens a submenu for the warnings; pz has no submenu, so the row
        // is read-only.
        .values = &.{},
        .fallback = "true",
        .json = .boolean,
    },
    .{
        .id = "model-thinking",
        .label = "Default thinking level per model",
        .description = model_levels_help,
        .key = "modelThinkingLevels",
        .read = .model_levels,
        .part_reason = model_levels_help,
        // pi opens a submenu for the thinking levels; pz has no submenu, so
        // the row is read-only.
        .values = &.{},
        .fallback = "none",
        .json = .text,
    },
    .{
        .id = "tui-mode",
        .label = "TUI mode",
        .description = "Interface layout; regular mode uses the terminal's normal scrollback",
        .key = "tuiMode",
        .values = &.{ "regular", "fullscreen" },
        .fallback = "fullscreen",
        .json = .text,
    },
    .{
        .id = "fullscreen-exit-output",
        .label = "Fullscreen exit output",
        .description = "Print the transcript or only a session resume hint when exiting fullscreen mode",
        .key = "fullscreenExitOutput",
        .values = &.{ "transcript", "resume-hint" },
        .fallback = "transcript",
        .json = .text,
    },
    .{
        .id = "fullscreen-scrollbar",
        .label = "Fullscreen scrollbar",
        .description = "Scrollbar behavior in fullscreen mode; has no effect in regular mode",
        .key = "fullscreenScrollbar",
        .read = .scrollbar,
        .values = &.{ "auto", "always", "hidden" },
        .fallback = "auto",
        .json = .text,
    },
    .{
        .id = "fullscreen-copy-on-select",
        .label = "Fullscreen copy on select",
        .description = "Automatically copy selected text in fullscreen mode; disable to copy selections with Ctrl+X",
        .key = "fullscreenCopyOnSelect",
        .values = &.{ "true", "false" },
        .fallback = "true",
        .json = .boolean,
    },
    .{
        .id = "fullscreen-wheel-scroll-lines",
        .label = "Fullscreen wheel scrolling",
        .description = "Lines per mouse-wheel event in fullscreen mode (auto uses 3)",
        .key = "fullscreenWheelScrollLines",
        .read = .wheel_lines,
        .values = &.{ "auto", "1", "2", "3", "5", "10" },
        .fallback = "auto",
        .json = .wheel_lines,
    },
    .{
        .id = "theme",
        .label = "Theme",
        .description = "Color theme for the interface",
        .key = "theme",
        // pi opens a submenu for the themes; pz cycles the themes it knows.
        .values = &.{ "dark", "light" },
        .fallback = "dark",
        .json = .text,
    },
};

/// The key of a row without its block: "terminal.showImages" is the key
/// "showImages" of the block "terminal".
fn rootOf(key: []const u8) []const u8 {
    const dot = std.mem.indexOfScalar(u8, key, '.') orelse return key;
    return key[0..dot];
}

/// The entry of pz's key list for the key of the row, if it has one.
fn keyEntry(key: []const u8) ?config.SettingsKey {
    const root = rootOf(key);
    for (config.pi_settings_keys) |entry| {
        if (entry.block == .resources) continue;
        if (!std.mem.eql(u8, entry.name, root)) continue;
        return entry;
    }
    return null;
}

/// True when pz acts on the setting, so the row can be changed here.
///
/// The rule is the one of `config.pi_settings_keys`: pz acts on a key when
/// that list says pz acts on it, and on every key of a block it acts on. A
/// key pz's list does not know - one of pi 1.4.0's newer keys - is not acted
/// on.
/// True when the setting can be changed in the selector and written to the
/// profile's settings.json: pz acts on it, or pi reads it and pz writes it
/// even though no part of the run follows it yet (`Row.save_only`).
pub fn editable(row: Row) bool {
    if (row.part_reason.len > 0) return false;
    if (row.save_only) return true;
    const key = row.key orelse return false;
    const entry = keyEntry(key) orelse return false;
    return entry.status == .honoured;
}

/// Why pz does not act on the setting. Never empty for a read-only row.
pub fn reason(row: Row) []const u8 {
    if (row.part_reason.len > 0) return row.part_reason;
    const key = row.key orelse return "pz keeps this setting in the session";
    const entry = keyEntry(key) orelse return row.note;
    if (entry.status == .honoured) return "";
    return entry.reason;
}

/// The value of the key in the settings, as the text the selector shows.
///
/// The text is borrowed from the settings when the value is a string, and is
/// "true" or "false" for a boolean. A number has no text here: the settings
/// of pi that the selector shows are booleans and strings.
pub fn readValue(settings: ?std.json.Value, key_path: []const u8) ?[]const u8 {
    const value = lookup(settings, key_path) orelse return null;
    return switch (value) {
        .bool => |b| if (b) "true" else "false",
        .string => |s| s,
        else => null,
    };
}

/// The value of the key in the settings, as the JSON pi writes.
pub fn readJson(settings: ?std.json.Value, key_path: []const u8) ?std.json.Value {
    return lookup(settings, key_path);
}

/// The value column of a row: the profile's value of pi's key, read back the
/// way pi reads it (`Row.read`), or pi's default when the settings do not
/// set the key.
///
/// The text is owned by `alloc`.
pub fn valueText(alloc: std.mem.Allocator, settings: ?std.json.Value, row: Row) ![]const u8 {
    const key = row.key orelse return alloc.dupe(u8, row.fallback);
    const value = lookup(settings, key) orelse return alloc.dupe(u8, row.fallback);
    if (row.json == .milliseconds) {
        // The file can change after startup. Leave a bad value editable.
        const ms = @import("pi_retry_settings.zig").idleMs(value) catch return alloc.dupe(u8, "invalid");
        for (row.values) |label| {
            if (idleTimeoutMs(label) == ms) return alloc.dupe(u8, label);
        }
        return std.fmt.allocPrint(alloc, "{d} ms", .{ms});
    }
    switch (row.read) {
        .plain => switch (value) {
            .bool => |b| return alloc.dupe(u8, if (b) "true" else "false"),
            .string => |s| return alloc.dupe(u8, s),
            // pi's numbers: `String(config.editorPaddingX)` in its selector
            // (`settings-selector.js`), i.e. the digits of the file.
            .integer => |n| return std.fmt.allocPrint(alloc, "{d}", .{n}),
            else => return alloc.dupe(u8, row.fallback),
        },
        // pi's `getOutputPad()`: `this.settings.outputPad === 0 ? 0 :
        // SETTINGS_DEFAULTS.outputPad` (`core/settings-manager.js:1105-1107`).
        .output_pad => return alloc.dupe(
            u8,
            if (value == .integer and value.integer == 0) "0" else row.fallback,
        ),
        .model_levels => {
            if (value != .object) return alloc.dupe(u8, "invalid");
            const n = value.object.count();
            return if (n == 1) alloc.dupe(u8, "1 entry") else std.fmt.allocPrint(alloc, "{d} entries", .{n});
        },
        .queue_mode => return alloc.dupe(u8, QueueMode.fromJson(value).label()),
        .scrollbar => return alloc.dupe(u8, scrollbarText(value)),
        .wheel_lines => {
            if (wheelLines(value)) |n| return std.fmt.allocPrint(alloc, "{d}", .{n});
            return alloc.dupe(u8, "auto");
        },
    }
}

pub fn scrollbarText(value: std.json.Value) []const u8 {
    if (value == .string and (std.mem.eql(u8, value.string, "always") or std.mem.eql(u8, value.string, "hidden"))) return value.string;
    return "auto";
}

pub fn wheelLines(value: std.json.Value) ?usize {
    const n = switch (value) {
        .integer => |i| std.math.cast(usize, i) orelse return null,
        .string => |s| std.fmt.parseUnsigned(usize, s, 10) catch return null,
        else => return null,
    };
    return if (n == 0) null else n;
}

/// The value at the path of the settings, if the settings have it.
fn lookup(settings: ?std.json.Value, key_path: []const u8) ?std.json.Value {
    var current = settings orelse return null;
    var it = std.mem.splitScalar(u8, key_path, '.');
    while (it.next()) |key| {
        if (current != .object) return null;
        current = current.object.get(key) orelse return null;
    }
    return current;
}

/// The JSON value of a row's text, the way pi writes the setting.
pub fn jsonValue(row: Row, text: []const u8) std.json.Value {
    return switch (row.json) {
        .boolean => .{ .bool = std.mem.eql(u8, text, "true") },
        .text => .{ .string = text },
        .number => .{ .integer = std.fmt.parseInt(i64, text, 10) catch 0 },
        .wheel_lines => if (std.fmt.parseUnsigned(i64, text, 10)) |n|
            .{ .integer = n }
        else |_|
            .{ .string = "auto" },
        .boolean_or_header => if (std.mem.eql(u8, text, "header"))
            .{ .string = text }
        else
            .{ .bool = std.mem.eql(u8, text, "true") },
        // pi's idle timeout is a number of milliseconds, and "disabled" for
        // no timeout at all (`core/http-dispatcher.js`).
        .milliseconds => if (std.mem.eql(u8, text, "disabled"))
            .{ .string = text }
        else
            .{ .integer = idleTimeoutMs(text) },
    };
}

/// The number of milliseconds of pi's idle timeout label ("5 min").
pub fn idleTimeoutMs(label: []const u8) i64 {
    const table = [_]struct { label: []const u8, ms: i64 }{
        .{ .label = "30 sec", .ms = 30_000 },
        .{ .label = "1 min", .ms = 60_000 },
        .{ .label = "2 min", .ms = 120_000 },
        .{ .label = "5 min", .ms = 300_000 },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry.label, label)) return entry.ms;
    }
    return 0;
}

/// The settings file of the profile, as the selector reads it.
///
/// Null when the profile has no settings file: every setting then shows the
/// value pi defaults to.
pub fn readSettings(arena: std.mem.Allocator, settings_path: []const u8) !?std.json.Value {
    const file = iog.openFile(std.Io.Dir.cwd(), settings_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer iog.close(file);
    const bytes = try iog.readFileAllocHandle(arena, file, 4 * 1024 * 1024);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, bytes, .{});
    return parsed.value;
}

/// Write the value of a setting to the profile's settings.json, the way pi
/// writes it.
///
/// pi reads the file, changes the one key and writes the file back with a
/// two-space indent (`core/settings-manager.js:449-472`). The keys the file
/// had are kept as they were, and a key the file did not have is added at
/// the end.
pub fn writeSetting(
    alloc: std.mem.Allocator,
    settings_path: []const u8,
    key_path: []const u8,
    value: std.json.Value,
) !void {
    const Update = struct {
        key: []const u8,
        value: std.json.Value,

        pub fn apply(self: @This(), arena: std.mem.Allocator, root: *std.json.Value) !void {
            try setPath(arena, root, self.key, self.value);
        }
    };
    try modifyFile(alloc, settings_path, Update{ .key = key_path, .value = value });
}

/// Apply a JSON settings edit to the latest file while holding its sibling
/// lock. Callback validation failures leave both the file and its mode intact.
pub fn modifyFile(alloc: std.mem.Allocator, settings_path: []const u8, update: anytype) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = std.Io.Dir.cwd();
    const target = iog.realpathAlloc(arena, dir, settings_path) catch |err| switch (err) {
        error.FileNotFound => settings_path,
        else => return err,
    };
    // Lock a stable sibling across read/modify/replace. Locking the settings
    // file itself would stop protecting the name once it is replaced.
    const lock_path = try std.fmt.allocPrint(arena, "{s}.pz-lock", .{target});
    const lock = try dir.createFile(iog.get(), lock_path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
    defer iog.close(lock);
    const permissions: std.Io.File.Permissions = if (dir.openFile(iog.get(), target, .{ .mode = .read_write })) |file| blk: {
        defer iog.close(file);
        break :blk (try file.stat(iog.get())).permissions;
    } else |err| switch (err) {
        error.FileNotFound => .default_file,
        else => return err,
    };
    var root: std.json.Value = (try readSettings(arena, target)) orelse .{ .object = .{} };
    try update.apply(arena, &root);
    const text = try std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_2 });
    var replacement = try dir.createFileAtomic(iog.get(), target, .{ .replace = true, .permissions = permissions });
    defer replacement.deinit(iog.get());
    try iog.fileWriteAll(replacement.file, text);
    try replacement.file.sync(iog.get());
    try replacement.replace(iog.get());
}

/// Set the value at the path of the settings, creating the blocks of the
/// path when the file does not have them.
fn setPath(alloc: std.mem.Allocator, root: *std.json.Value, key_path: []const u8, value: std.json.Value) !void {
    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, key_path, '.');
    while (it.next()) |part| {
        if (count == parts.len) return error.TooDeep;
        parts[count] = part;
        count += 1;
    }
    if (count == 0) return error.InvalidKey;
    var current = root;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (current.* != .object) return error.SettingsExpectedObject;
        const entry = try current.object.getOrPut(alloc, parts[i]);
        if (i + 1 == count) {
            entry.value_ptr.* = value;
        } else {
            if (!entry.found_existing) entry.value_ptr.* = .{ .object = .{} };
            current = entry.value_ptr;
        }
    }
}

test "UX11: the settings list is pi 1.4.0's list, in pi's order" {
    try std.testing.expectEqual(@as(usize, 33), rows.len);
    // The first settings of pi's list, and the last one.
    try std.testing.expectEqualStrings("Auto-compact", rows[0].label);
    try std.testing.expectEqualStrings("Auto-resize images", rows[1].label);
    try std.testing.expectEqualStrings("Skill commands", rows[3].label);
    try std.testing.expectEqualStrings("Steering mode", rows[10].label);
    try std.testing.expectEqualStrings("Hide thinking", rows[16].label);
    try std.testing.expectEqualStrings("Quiet startup", rows[20].label);
    try std.testing.expectEqualStrings("Theme", rows[32].label);
    // Every row names the key of pi's settings file it shows.
    for (rows) |row| {
        try std.testing.expect(row.key != null);
        try std.testing.expect(row.label.len > 0);
        try std.testing.expect(row.description.len > 0);
    }
    // Every id of pi's list is here, once.
    for (rows) |row| {
        var seen: usize = 0;
        for (rows) |other| {
            if (std.mem.eql(u8, row.id, other.id)) seen += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), seen);
    }
}

test "UX11: the settings pz acts on are the keys of pz's own list" {
    // The rule of `config.pi_settings_keys`: pz acts on a key when that list
    // says so, and on every key of a block it acts on. UX-39's rows are the
    // exception the list cannot express: pi reads the key, pz shows and saves
    // it, and nothing of the run follows it yet (`Row.save_only`). A row of its
    // own can still be read-only with a reason of its own (`Row.part_reason`).
    for (rows) |row| {
        const key = row.key.?;
        const root = rootOf(key);
        var known = false;
        for (config.pi_settings_keys) |entry| {
            if (entry.block == .resources) continue;
            if (!std.mem.eql(u8, entry.name, root)) continue;
            known = true;
            if (row.part_reason.len > 0) {
                try std.testing.expect(!editable(row));
                try std.testing.expectEqualStrings(row.part_reason, reason(row));
                continue;
            }
            try std.testing.expectEqual(entry.status == .honoured or row.save_only, editable(row));
        }
        if (!known) {
            // A key of pi 1.4.0 that pz's list predates: not acted on.
            try std.testing.expect(!editable(row));
            try std.testing.expect(reason(row).len > 0);
        }
    }
    // The settings pz acts on in a Pi-profile run.
    var editable_labels: std.ArrayList([]const u8) = .empty;
    defer editable_labels.deinit(std.testing.allocator);
    for (rows) |row| {
        if (!editable(row)) continue;
        try editable_labels.append(std.testing.allocator, row.label);
    }
    const summary = try std.mem.join(std.testing.allocator, ", ", editable_labels.items);
    defer std.testing.allocator.free(summary);
    // IR-5: `showHardwareCursor` is one of them now — the selector row pi has
    // for it (`settings-selector.js`, `values: ["true", "false"]`) is live.
    // UX-39: the image, padding, autocomplete and terminal rows are live too
    // (`Row.save_only` for the ones nothing of the run follows yet), and the
    // list pz cannot change is the same one it was. B6-FILE2: the resize of
    // a prompt picture reads `images.autoResize` (`getImageAutoResize()`).
    // R-18: `Block images` is one of them: the request of a Pi-profile run
    // drops the images of a user or tool-result message
    // (`core/sdk.js:161-190`), so its row is acted on and no longer
    // `save_only`.
    try std.testing.expectEqualStrings(
        "Auto-compact, Auto-resize images, Block images, Skill commands, Show hardware cursor, " ++
            "Editor padding, Output padding, Autocomplete max items, Clear on shrink, " ++
            "Terminal progress, Steering mode, Follow-up mode, Session share destination, " ++
            "HTTP idle timeout, Quiet startup, TUI mode, " ++
            "Fullscreen scrollbar, Fullscreen wheel scrolling, Theme",
        summary,
    );
    // Every read-only row says why pz does not act on it.
    for (rows) |row| {
        if (editable(row)) continue;
        try std.testing.expect(reason(row).len > 0);
    }
}

test "UX11: a value is read from the settings of the profile" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"enableSkillCommands":false,"quietStartup":"header","compaction":{"enabled":false},"theme":"light"}
    , .{});
    try std.testing.expectEqualStrings("false", readValue(settings, "enableSkillCommands").?);
    try std.testing.expectEqualStrings("header", readValue(settings, "quietStartup").?);
    try std.testing.expectEqualStrings("false", readValue(settings, "compaction.enabled").?);
    try std.testing.expectEqualStrings("light", readValue(settings, "theme").?);
    // A key the settings do not have has no value.
    try std.testing.expect(readValue(settings, "hideThinkingBlock") == null);
    try std.testing.expect(readValue(settings, "terminal.showImages") == null);
}

test "UX11: the value of a row is written the way pi writes it" {
    const bool_row = rows[3]; // Skill commands
    try std.testing.expectEqual(true, jsonValue(bool_row, "true").bool);
    try std.testing.expectEqual(false, jsonValue(bool_row, "false").bool);
    // pi's quiet startup takes a boolean or the string "header".
    const quiet = rows[20];
    try std.testing.expectEqual(true, jsonValue(quiet, "true").bool);
    try std.testing.expectEqualStrings("header", jsonValue(quiet, "header").string);
    // A number stays a number.
    const padding = rows[5];
    try std.testing.expectEqual(@as(i64, 2), jsonValue(padding, "2").integer);
    // pi's idle timeout is a number of milliseconds.
    const idle = rows[14];
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"httpIdleTimeoutMs\":120000}", .{});
    defer parsed.deinit();
    const shown = try valueText(a, parsed.value, idle);
    defer a.free(shown);
    try std.testing.expectEqualStrings("2 min", shown);
    for ([_][]const u8{ "0", "200", "60000", "300000" }, [_][]const u8{ "disabled", "200 ms", "1 min", "5 min" }) |raw, want| {
        parsed.value.object.getPtr("httpIdleTimeoutMs").?.* = .{ .string = raw };
        const label = try valueText(a, parsed.value, idle);
        defer a.free(label);
        try std.testing.expectEqualStrings(want, label);
    }
    try std.testing.expectEqual(@as(i64, 300_000), jsonValue(idle, "5 min").integer);
    try std.testing.expectEqualStrings("disabled", jsonValue(idle, "disabled").string);
}

test "Pi queue modes: the selector edits and saves the two queues independently" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(path);
    const steering = rowById("steering-mode").?;
    const follow_up = rowById("follow-up-mode").?;
    for ([_]Row{ steering, follow_up }) |row| {
        try std.testing.expect(editable(row));
        try std.testing.expect(!row.save_only);
        const initial = try valueText(alloc, null, row);
        defer alloc.free(initial);
        try std.testing.expectEqualStrings("one-at-a-time", initial);
        try writeSetting(alloc, path, row.key.?, jsonValue(row, "all"));
    }
    try writeSetting(alloc, path, steering.key.?, jsonValue(steering, "one-at-a-time"));
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const saved = try readSettings(arena.allocator(), path);
    try std.testing.expectEqualStrings("one-at-a-time", readValue(saved, "steeringMode").?);
    try std.testing.expectEqualStrings("all", readValue(saved, "followUpMode").?);
}

test "Pi queue modes: the selector shows the effective mode for invalid values" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"steeringMode":"ALL","followUpMode":true}
    , .{});
    defer parsed.deinit();
    for ([_][]const u8{ "steering-mode", "follow-up-mode" }) |id| {
        const text = try valueText(alloc, parsed.value, rowById(id).?);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("one-at-a-time", text);
    }
}

test "UX11: a changed value is written to the profile's settings.json" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(path);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data =
        \\{
        \\  "defaultProvider": "stub",
        \\  "enableSkillCommands": true
        \\}
    });

    try writeSetting(alloc, path, "enableSkillCommands", .{ .bool = false });
    const written = try iog.openFileAbsolute(path, .{});
    defer iog.close(written);
    const bytes = try iog.readFileAllocHandle(alloc, written, 64 * 1024);
    defer alloc.free(bytes);
    // The keys the file had are kept, the changed key is written, and the
    // file has pi's two-space indent.
    try std.testing.expectEqualStrings(
        \\{
        \\  "defaultProvider": "stub",
        \\  "enableSkillCommands": false
        \\}
    , bytes);

    // A key of a block is written in the block.
    try writeSetting(alloc, path, "compaction.enabled", .{ .bool = false });
    const again = try iog.openFileAbsolute(path, .{});
    defer iog.close(again);
    const bytes2 = try iog.readFileAllocHandle(alloc, again, 64 * 1024);
    defer alloc.free(bytes2);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes2, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("compaction").?.object.get("enabled").?.bool);
    try std.testing.expectEqualStrings("stub", parsed.value.object.get("defaultProvider").?.string);
}

test "UX11: a value is written to a settings file that does not exist yet" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(path);

    try writeSetting(alloc, path, "enableSkillCommands", .{ .bool = true });
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    const bytes = try iog.readFileAllocHandle(alloc, file, 64 * 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("{\n  \"enableSkillCommands\": true\n}", bytes);
}

test "IR8 tuiMode: pi's settings selector lists TUI mode and persists it" {
    // `settings-selector.js:487-492` lists one row for `tuiMode`
    // (`values: ["regular", "fullscreen"]`, `currentValue: config.tuiMode`).
    // pz's row is that row, and because pz acts on the key now the row is
    // editable: the value shown is the profile's settings.json, and a change
    // is written back the way pi writes it.
    const want = struct {
        id: []const u8 = "tui-mode",
        label: []const u8 = "TUI mode",
        description: []const u8 = "Interface layout; regular mode uses the terminal's normal scrollback",
    }{};
    var row: ?Row = null;
    for (rows) |candidate| {
        if (std.mem.eql(u8, candidate.id, want.id)) row = candidate;
    }
    const selected = row orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want.label, selected.label);
    try std.testing.expectEqualStrings(want.description, selected.description);
    try std.testing.expectEqualStrings("tuiMode", selected.key.?);
    // pi's list is `["regular", "fullscreen"]`, in that order, and pi's
    // default is `fullscreen` (`core/settings-defaults.js:61`).
    try std.testing.expectEqual(@as(usize, 2), selected.values.len);
    try std.testing.expectEqualStrings("regular", selected.values[0]);
    try std.testing.expectEqualStrings("fullscreen", selected.values[1]);
    try std.testing.expectEqualStrings("fullscreen", selected.fallback);
    // pz acts on the key, so the selector can change it.
    try std.testing.expect(editable(selected));
    try std.testing.expectEqualStrings("", reason(selected));

    const alloc = std.testing.allocator;
    // The value column shows the profile's setting, and the value pi defaults
    // to when the file does not have it.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"tuiMode\":\"regular\"}", .{});
    try std.testing.expectEqualStrings("regular", readValue(settings, selected.key.?).?);
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
    try std.testing.expect(readValue(empty, selected.key.?) == null);

    // A change to the row is written to the profile's settings.json.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(path);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data = "{\n  \"theme\": \"dark\"\n}" });
    try writeSetting(alloc, path, selected.key.?, jsonValue(selected, "regular"));
    const written = try iog.openFileAbsolute(path, .{});
    defer iog.close(written);
    const bytes = try iog.readFileAllocHandle(alloc, written, 64 * 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("{\n  \"theme\": \"dark\",\n  \"tuiMode\": \"regular\"\n}", bytes);
}

// ── UXR2-39: the seven settings that said "(not supported in pz)" ─────────

/// The seven rows of UX-39, with the value and the choices pi 1.4.0 shows.
///
/// The labels and the values of the choices are quoted from
/// `modes/interactive/components/settings-selector.js` (`Auto-resize images`,
/// `Block images`, `Editor padding`, `Output padding`, `Autocomplete max
/// items`, `Clear on shrink`, `Terminal progress`), and the defaults from
/// `core/settings-defaults.js` (`images.autoResize: true`,
/// `images.blockImages: false`, `editorPaddingX: 0`, `outputPad: 1`,
/// `autocompleteMaxVisible: 5`, `terminal.clearOnShrink: false`,
/// `terminal.showTerminalProgress: false`). They are the values the audit's
/// `pi-settings-120x40/02-settings` snapshot shows.
const ux39 = [_]struct {
    id: []const u8,
    label: []const u8,
    key: []const u8,
    value: []const u8,
    values: []const []const u8,
}{
    .{ .id = "auto-resize-images", .label = "Auto-resize images", .key = "images.autoResize", .value = "true", .values = &.{ "true", "false" } },
    .{ .id = "block-images", .label = "Block images", .key = "images.blockImages", .value = "false", .values = &.{ "true", "false" } },
    .{ .id = "editor-padding", .label = "Editor padding", .key = "editorPaddingX", .value = "0", .values = &.{ "0", "1", "2", "3" } },
    .{ .id = "output-padding", .label = "Output padding", .key = "outputPad", .value = "1", .values = &.{ "0", "1" } },
    .{ .id = "autocomplete-max-visible", .label = "Autocomplete max items", .key = "autocompleteMaxVisible", .value = "5", .values = &.{ "3", "5", "7", "10", "15", "20" } },
    .{ .id = "clear-on-shrink", .label = "Clear on shrink", .key = "terminal.clearOnShrink", .value = "false", .values = &.{ "true", "false" } },
    .{ .id = "terminal-progress", .label = "Terminal progress", .key = "terminal.showTerminalProgress", .value = "false", .values = &.{ "true", "false" } },
};

fn rowById(id: []const u8) ?Row {
    for (rows) |row| {
        if (std.mem.eql(u8, row.id, id)) return row;
    }
    return null;
}

test "UXR2-39 the seven settings show pi's value, not (not supported in pz)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A profile whose settings.json sets nothing: every row shows pi's
    // default.
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
    for (ux39) |want| {
        const row = rowById(want.id) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(want.label, row.label);
        try std.testing.expectEqualStrings(want.key, row.key.?);
        // `settings-selector.js`'s `values` of the row, in pi's order.
        try std.testing.expectEqual(want.values.len, row.values.len);
        for (want.values, row.values) |a, b| try std.testing.expectEqualStrings(a, b);
        // The row is not read-only any more: it shows pi's default.
        try std.testing.expect(editable(row));
        const text = try valueText(alloc, empty, row);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(want.value, text);
        try std.testing.expect(!std.mem.eql(u8, text, unsupported_value));
        // With no settings file at all the same default is shown.
        const none = try valueText(alloc, null, row);
        defer alloc.free(none);
        try std.testing.expectEqualStrings(want.value, none);
    }

    // A profile that sets the keys shows its values, read the way pi reads
    // them (`getImageAutoResize`, `getBlockImages`, `getEditorPaddingX`,
    // `getOutputPad`, `getAutocompleteMaxVisible`, `getClearOnShrink`).
    const set = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"images":{"autoResize":false,"blockImages":true},"editorPaddingX":3,"outputPad":0,
        \\ "autocompleteMaxVisible":10,"terminal":{"clearOnShrink":true,"showTerminalProgress":true}}
    , .{});
    const shown = [_][]const u8{ "false", "true", "3", "0", "10", "true", "true" };
    for (ux39, shown) |want, expect| {
        const row = rowById(want.id) orelse return error.TestUnexpectedResult;
        const text = try valueText(alloc, set, row);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(expect, text);
    }
    // pi's `outputPad` getter is `0` or its default `1`
    // (`core/settings-manager.js:1105-1107`), so a `2` in the file shows `1`.
    const odd = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"outputPad\":2}", .{});
    const pad_text = try valueText(alloc, odd, rowById("output-padding").?);
    defer alloc.free(pad_text);
    try std.testing.expectEqualStrings("1", pad_text);
}

test "display preferences normalize wheel and scrollbar values and save Pi wheel counts as numbers" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const data = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"fullscreenWheelScrollLines":0,"fullscreenScrollbar":"unknown"}
    , .{});
    for ([_][]const u8{ "fullscreen-wheel-scroll-lines", "fullscreen-scrollbar" }) |id| {
        const text = try valueText(alloc, data, rowById(id).?);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("auto", text);
    }
    const wheel = rowById("fullscreen-wheel-scroll-lines").?;
    try std.testing.expectEqual(@as(i64, 5), jsonValue(wheel, "5").integer);
    try std.testing.expectEqualStrings("auto", jsonValue(wheel, "auto").string);
    try std.testing.expectEqual(@as(?usize, 7), wheelLines(.{ .string = "7" }));
}

test "display preferences preserve malformed settings objects byte for byte" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(path);
    for ([_][]const u8{ "[]", "{\"terminal\":\"custom\"}" }) |original| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data = original });
        try std.testing.expectError(error.SettingsExpectedObject, writeSetting(alloc, path, "terminal.clearOnShrink", .{ .bool = true }));
        const file = try iog.openFileAbsolute(path, .{});
        defer iog.close(file);
        const bytes = try iog.readFileAllocHandle(alloc, file, 256);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(original, bytes);
    }
}

test "UXR2-39 a change to each of the seven is written to pi's key in the profile's settings.json" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(path);
    // pi's settings file with a key of its own, so the write has something
    // to keep.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data = "{\n  \"theme\": \"dark\"\n}" });

    for (ux39) |want| {
        const row = rowById(want.id) orelse return error.TestUnexpectedResult;
        // The value pi cycles to: the choice after the one that is shown,
        // which is the second entry of every row of pi's list.
        const next = want.values[1];
        try writeSetting(alloc, path, row.key.?, jsonValue(row, next));

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const settings = (try readSettings(arena, path)) orelse return error.TestUnexpectedResult;
        // The key pi writes is the key that changed, in pi's shape.
        const stored = readJson(settings, row.key.?) orelse return error.TestUnexpectedResult;
        switch (jsonValue(row, next)) {
            .bool => |b| try std.testing.expectEqual(b, stored.bool),
            .integer => |n| try std.testing.expectEqual(n, stored.integer),
            else => return error.TestUnexpectedResult,
        }
        // The key the file already had is still there.
        try std.testing.expectEqualStrings("dark", readJson(settings, "theme").?.string);
        // And the row reads the value back the way pi reads it.
        const text = try valueText(alloc, settings, row);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(next, text);
    }

    // The keys are the ones pi's own setters write: a flat key stays at the
    // top of the file, and a block key is written inside its block
    // (`core/settings-manager.js` `setEditorPaddingX`, `setImageAutoResize`,
    // `setClearOnShrink`).
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = (try readSettings(arena, path)) orelse return error.TestUnexpectedResult;
    const top = settings.object;
    try std.testing.expect(top.get("editorPaddingX").? == .integer);
    try std.testing.expect(top.get("outputPad").? == .integer);
    try std.testing.expect(top.get("autocompleteMaxVisible").? == .integer);
    try std.testing.expect(top.get("images").?.object.get("autoResize").? == .bool);
    try std.testing.expect(top.get("images").?.object.get("blockImages").? == .bool);
    try std.testing.expect(top.get("terminal").?.object.get("clearOnShrink").? == .bool);
    try std.testing.expect(top.get("terminal").?.object.get("showTerminalProgress").? == .bool);
}

test "UXR2-39 clear-on-shrink and autocomplete-max-visible are acted on by the run" {
    // The two rows of UX-39 that the running session follows: the inline
    // screen's `clearOnShrink` (`modes/tui/main_screen.zig:315`) and the
    // editor's dropdown limit (`modes/tui/cmdpicker.zig` `Picker.max_visible`,
    // pi-tui's `autocompleteMaxVisible`). `app/runtime.zig` reads both from
    // the profile's settings.json (`readPiRunSettings`).
    const clear = rowById("clear-on-shrink") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("terminal.clearOnShrink", clear.key.?);
    try std.testing.expectEqualStrings("false", clear.fallback);
    try std.testing.expect(editable(clear));
    try std.testing.expect(!clear.save_only);
    const auto = rowById("autocomplete-max-visible") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("autocompleteMaxVisible", auto.key.?);
    try std.testing.expectEqualStrings("5", auto.fallback);
    try std.testing.expect(editable(auto));
    try std.testing.expect(!auto.save_only);
    // B6-FILE2: the resize of a prompt picture follows `images.autoResize`.
    const resize = rowById("auto-resize-images") orelse return error.TestUnexpectedResult;
    try std.testing.expect(editable(resize));
    try std.testing.expect(!resize.save_only);
    // R-18: `images.blockImages` is acted on too - the request of a
    // Pi-profile run drops the images of a user or tool-result message
    // (`core/sdk.js:161-190`), so the row is no longer save-only.
    const block = rowById("block-images") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("images.blockImages", block.key.?);
    try std.testing.expectEqualStrings("false", block.fallback);
    try std.testing.expect(editable(block));
    try std.testing.expect(!block.save_only);
    const padding = rowById("output-padding") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("outputPad", padding.key.?);
    try std.testing.expect(editable(padding));
    try std.testing.expect(!padding.save_only);
    // Rows whose values are stored for Pi keep their save-only label.
    for ([_][]const u8{
        "editor-padding", "terminal-progress",
    }) |id| {
        const row = rowById(id) orelse return error.TestUnexpectedResult;
        try std.testing.expect(row.save_only);
        try std.testing.expect(editable(row));
    }
}

test "UXR2-39 /settings shows pi's values in pi's rows" {
    // The list the runtime builds for `/settings` in a Pi-profile run: pi's
    // 33 rows, the value of the profile's settings.json (or pi's default),
    // and pi's choices. Rendered at 120x40, the rows of the audit's
    // `pi-settings-120x40/02-settings` snapshot are what pz shows.
    const overlay_mod = @import("../modes/tui/overlay.zig");
    const frame_mod = @import("../modes/tui/frame.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"theme":"dark","tuiMode":"fullscreen","enableSkillCommands":true,"steeringMode":"all"}
    , .{});

    const ui_rows = try alloc.alloc(overlay_mod.SettingRow, rows.len);
    for (rows, ui_rows) |row, *slot| {
        if (editable(row) or row.part_reason.len != 0) {
            slot.* = .{
                .id = row.id,
                .label = row.label,
                .description = row.description,
                .value = @constCast(try valueText(alloc, settings, row)),
                .values = if (editable(row)) row.values else &.{},
            };
        } else {
            slot.* = .{
                .id = row.id,
                .label = row.label,
                .description = row.description,
                .value = try alloc.dupe(u8, unsupported_value),
                .values = &.{},
            };
        }
    }
    var ov = overlay_mod.Overlay.initSettings(ui_rows, "Settings");
    defer ov.deinit(alloc);
    ov.hint = "Type to search · Enter/Space to change · Esc to cancel";

    var frm = try frame_mod.Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);

    // Pi shows ten rows at a time. Search for the queue rows just beyond
    // the initial viewport and keep both frames for the checks below.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var buf: [120]u8 = undefined;
    for ([_][]const u8{ "", "mode" }) |query| {
        if (query.len != 0) try ov.settingsSearchAppend(alloc, query);
        frm.clear();
        try ov.render(&frm);
        for (0..frm.h) |y| {
            for (0..frm.w) |x| {
                const cp = (try frm.cell(x, y)).cp;
                buf[x] = if (cp <= 0x7f) @intCast(cp) else '?';
            }
            try text.appendSlice(alloc, buf[0..frm.w]);
            try text.append(alloc, '\n');
        }
    }

    // Both queue rows are visible, with independent values.
    for ([_][]const u8{ "Steering mode", "Follow-up mode" }, [_][]const u8{ "all", "one-at-a-time" }) |label, value| {
        const at = std.mem.indexOf(u8, text.items, label) orelse return error.TestUnexpectedResult;
        const rest = std.mem.trimStart(u8, text.items[at + label.len ..], " ");
        try std.testing.expect(std.mem.startsWith(u8, rest, value));
    }

    // The seven rows of UX-39, each with the value pi's snapshot shows. Pi's
    // list pads the label to the widest label of the list and then writes two
    // spaces and the value (`pi-tui/dist/components/settings-list.js`
    // `maxLabelWidth`, `const separator = "  "`), so the value is the token
    // after the label on the same row.
    for (ux39) |want| {
        var found = false;
        var lines = std.mem.splitScalar(u8, text.items, '\n');
        while (lines.next()) |line| {
            const at = std.mem.indexOf(u8, line, want.label) orelse continue;
            var rest = line[at + want.label.len ..];
            rest = std.mem.trimStart(u8, rest, " ");
            // The value ends at the padding before the box's right border.
            var end: usize = 0;
            while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '-')) : (end += 1) {}
            if (!std.mem.eql(u8, rest[0..end], want.value)) continue;
            found = true;
            break;
        }
        if (found) continue;
        std.debug.print("missing row: {s} {s}\n---\n{s}\n", .{ want.label, want.value, text.items });
        return error.TestUnexpectedResult;
    }
    // No row of pi's list says that pz cannot show it any more: every one of
    // the seven shows a value.
    for (ux39) |want| {
        var lines2 = std.mem.splitScalar(u8, text.items, '\n');
        while (lines2.next()) |line| {
            if (std.mem.indexOf(u8, line, want.label) == null) continue;
            if (std.mem.indexOf(u8, line, unsupported_value) != null) {
                std.debug.print("read-only row: {s}\n", .{line});
                return error.TestUnexpectedResult;
            }
        }
    }
}


test "UXR2-39 readSettings opens a relative settings path" {
    // A Pi-profile run in `.` hands readSettings a relative profile path (the
    // ux08 and CA1F-entry runtime tests on Linux); it must open it, not
    // assert that it is absolute.
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "settings.json", .data = "{\"theme\":\"dark\"}" });
    const rel = try std.fs.path.join(alloc, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "settings.json" });
    defer alloc.free(rel);
    try std.testing.expect(!std.fs.path.isAbsolute(rel));
    const value = (try readSettings(arena_state.allocator(), rel)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dark", value.object.get("theme").?.string);
}

test "PZZ Pi model thinking levels show a read-only count without exposing profile keys" {
    const a = std.testing.allocator;
    const row = rowById("model-thinking") orelse return error.MissingSetting;
    try std.testing.expect(!editable(row));
    try std.testing.expect(std.mem.indexOf(u8, reason(row), "settings.json") != null);
    for ([_][]const u8{ "{}", "false", "{}", "{\"private/model\":\"low\"}", "{\"a/m\":\"low\",\"b/m\":\"high\"}" }, 0..) |input, i| {
        const json = try std.fmt.allocPrint(a, "{{\"modelThinkingLevels\":{s}}}", .{input});
        defer a.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        const shown = try valueText(a, if (i == 0) null else parsed.value, row);
        defer a.free(shown);
        const expected = [_][]const u8{ "none", "invalid", "0 entries", "1 entry", "2 entries" };
        try std.testing.expectEqualStrings(expected[i], shown);
    }
}
