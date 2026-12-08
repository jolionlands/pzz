//! The owner's `pi-spark` 0.23.1 package (row P18), native.
//!
//! The package is one extension that bundles seven features
//! (`.pi-ref/packages/pi-spark@0.23.1/index.ts:19-32`): `credits`, `editor`,
//! `footer`, `presets`, `recap`, `title` and `write`. pz cannot run a
//! TypeScript extension, so the parts the owner uses are native here.
//!
//! ## What the owner uses
//!
//! the Pi profile inventory names the owner's `spark_disabled_features`:
//! `credits`, `recap` and `title`. Those three stay off, exactly as the
//! package's own `loadConfig` keeps them off when the settings say `false`
//! (`src/config/index.ts:33-36`). The four the owner keeps — `editor`,
//! `footer`, `presets` and `write` — are the ones pz implements.
//!
//! ## The commands the package registers
//!
//! The package registers its commands at `session_start`, so the inventory of
//! the Pi profile inventory (`commands: []`) shows none of them for the
//! owner's profile:
//!
//!   * `preset` — `src/features/presets/index.ts:29`, registered only when
//!     `spark.json` defines at least one preset;
//!   * `recap` — `src/features/recap/index.ts:17`, registered only when the
//!     `recap` feature is on (the owner's profile has it off);
//!   * `codex-resets` — `src/features/credits/providers/openai-codex.ts:150`,
//!     registered only when the `credits` feature is on (the owner's profile
//!     has it off).
//!
//! pz publishes `/preset` for a profile that defines presets, and publishes
//! neither `/recap` nor `/codex-resets`, because the owner's profile has both
//! features off.
//!
//! ## The flag and the shortcuts
//!
//! The package registers the flag `preset` (`src/features/presets/index.ts:12`)
//! and the shortcuts `ctrl+super+p` and `ctrl+shift+super+p`
//! (`:69` and `:76`) when the extension loads, whatever the settings say.
//! pz does the same: the flag and the two shortcuts exist in every run that
//! loads the package, and they do nothing when no preset is defined.
const std = @import("std");
const pi_profile = @import("pi_profile.zig");
const args_mod = @import("args.zig");

const Allocator = std.mem.Allocator;

/// The installed package (`package.json`), and the row's package.
pub const package_name = "pi-spark";
pub const version = "0.23.1";

/// The flag the package registers (`src/features/presets/index.ts:12-15`).
pub const flag_name = "preset";
pub const flag_description = "Model preset to use";

/// The command the package registers (`src/features/presets/index.ts:29-31`).
pub const command_name = "preset";
pub const command_description = "Switch model preset";

/// The two shortcuts the package registers (`src/features/presets/index.ts:69-78`).
pub const shortcut_forward = "ctrl+super+p";
pub const shortcut_backward = "ctrl+shift+super+p";
pub const shortcut_forward_description = "Cycle model preset forward";
pub const shortcut_backward_description = "Cycle model preset backward";

/// The notice the package shows when a run has no preset at all
/// (`src/features/presets/manager.ts:74-77` and `src/features/presets/index.ts:19-22`).
pub const no_presets_text = "No presets defined in spark.json";

/// The title of the package's preset selector (`src/features/presets/selector.ts:19`).
pub const selector_title = "Select preset";

// ---------------------------------------------------------------------------
// The settings the package reads (`src/config/schema.ts`, the feature configs).
// ---------------------------------------------------------------------------

/// The thinking levels a preset may name (`src/config/model.ts:5`).
pub const ThinkingLevel = enum {
    off,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn name(self: ThinkingLevel) []const u8 {
        return @tagName(self);
    }
};

/// The level a name stands for, or null when the name is not one of them.
pub fn thinkingLevelFromName(name: []const u8) ?ThinkingLevel {
    inline for (std.enums.values(ThinkingLevel)) |level| {
        if (std.mem.eql(u8, name, level.name())) return level;
    }
    return null;
}

/// The spinner the editor shows (`src/features/editor/config.ts:3`,
/// `src/features/editor/spinner.ts:7-30`).
pub const SpinnerPreset = enum { dots, lights, tildes, pulse };

/// Where the thinking level shows (`src/features/editor/config.ts:4`).
pub const ThinkingIndicator = enum { border, model };

/// Where the extension statuses show (`src/features/footer/config.ts:3`).
///
/// The first value is spelled `inline`, which is a Zig keyword, so the field
/// carries it in quotes; `@tagName` still spells it `inline`.
pub const StatusPosition = enum { @"inline", below };

/// The editor's settings (`src/features/editor/config.ts:6-9`).
pub const EditorConfig = struct {
    /// `tildes` is the default (`src/features/editor/spinner.ts:32`).
    spinner: SpinnerPreset = .tildes,
    /// `border` is the default (`src/features/editor/config.ts:9`).
    thinking_level_indicator: ThinkingIndicator = .border,
};

/// The footer's settings (`src/features/footer/config.ts:6-8`).
pub const FooterConfig = struct {
    /// `inline` is the default (`src/features/footer/index.ts:15`).
    status_position: StatusPosition = .@"inline",
};

/// One named preset (`src/features/presets/config.ts:3`, `src/config/model.ts:7-11`).
pub const Preset = struct {
    name: []const u8,
    provider: []const u8,
    model: []const u8,
    thinking_level: ThinkingLevel,
    /// The spelling the session keeps: `provider/model`. Owned with the preset.
    ref: []const u8,
};

/// Every feature's settings, resolved (`src/config/schema.ts:23-26`).
///
/// A feature that the settings turn off is `false` in the package's own
/// configuration; here a disabled feature is a `false` flag.
pub const Config = struct {
    /// The owner's profile has it off (`spark_disabled_features`).
    credits: bool = true,
    /// The owner's profile has it off.
    recap: bool = true,
    /// The owner's profile has it off.
    title: bool = true,
    editor: EditorConfig = .{},
    footer: FooterConfig = .{},
    /// The presets, owned by the caller of `configFromProfile`.
    presets: []Preset = &.{},
    write: bool = true,

    /// The presets and their `provider/model` spellings, in one allocation.
    pub fn deinit(self: *const Config, alloc: Allocator) void {
        for (self.presets) |preset| alloc.free(preset.ref);
        alloc.free(self.presets);
    }
};

/// The settings of the selected profile, with the package's own rules.
///
/// The package reads two files: the agent directory's `spark.json` and the
/// project's `.pi/spark.json` (`src/config/index.ts:57-59`), the project file
/// winning at the leaves it names. pz's profile holds the agent directory's
/// file (`app/pi_profile.zig`), and this reads it with the package's rules:
///
///   * a feature the settings do not mention runs with its defaults
///     (`src/config/index.ts:29-32`);
///   * a feature the settings set to `false` is off (`:33-36`);
///   * a feature whose value does not fit its schema runs with its defaults
///     too, and the package reports the problem (`:38-56`); pz keeps the
///     defaults silently;
///   * the presets are one record (`src/features/presets/config.ts:5`), so one
///     preset that does not fit takes the whole list with it.
pub fn configFromProfile(alloc: Allocator, profile: *const pi_profile.Profile) !Config {
    const spark = profile.spark;
    var config = Config{
        .credits = spark.credits orelse true,
        .recap = spark.recap orelse true,
        .title = spark.title orelse true,
        .write = spark.write orelse true,
    };
    if (spark.editor_spinner) |name| {
        config.editor.spinner = spinnerFromName(name) orelse config.editor.spinner;
    }
    if (spark.editor_thinking_level_indicator) |name| {
        config.editor.thinking_level_indicator = indicatorFromName(name) orelse config.editor.thinking_level_indicator;
    }
    if (spark.footer_status_position) |name| {
        config.footer.status_position = statusPositionFromName(name) orelse config.footer.status_position;
    }
    config.presets = try validPresets(alloc, spark.presets);
    return config;
}

/// The spinner a name stands for, or null when it names none.
pub fn spinnerFromName(name: []const u8) ?SpinnerPreset {
    inline for (std.enums.values(SpinnerPreset)) |preset| {
        if (std.mem.eql(u8, name, @tagName(preset))) return preset;
    }
    return null;
}

/// The indicator a name stands for, or null when it names none.
pub fn indicatorFromName(name: []const u8) ?ThinkingIndicator {
    inline for (std.enums.values(ThinkingIndicator)) |value| {
        if (std.mem.eql(u8, name, @tagName(value))) return value;
    }
    return null;
}

/// The status position a name stands for, or null when it names none.
pub fn statusPositionFromName(name: []const u8) ?StatusPosition {
    inline for (std.enums.values(StatusPosition)) |value| {
        if (std.mem.eql(u8, name, @tagName(value))) return value;
    }
    return null;
}

/// The presets that fit the package's schema; none when one of them does not.
///
/// The caller owns the result: every preset's `provider/model` spelling and
/// the preset array itself are one allocation.
fn validPresets(alloc: Allocator, presets: []const pi_profile.Preset) Allocator.Error![]Preset {
    if (presets.len == 0) return &.{};
    // One bad preset takes the whole list with it (`src/features/presets/config.ts:5`).
    for (presets) |preset| {
        const provider = preset.provider orelse return &.{};
        const model = preset.model orelse return &.{};
        const thinking = preset.thinking_level orelse return &.{};
        if (provider.len == 0 or model.len == 0) return &.{};
        if (thinkingLevelFromName(thinking) == null) return &.{};
    }
    const out = try alloc.alloc(Preset, presets.len);
    errdefer alloc.free(out);
    var made: usize = 0;
    errdefer for (out[0..made]) |preset| alloc.free(preset.ref);
    for (presets, 0..) |preset, i| {
        const provider = preset.provider.?;
        const model = preset.model.?;
        const ref = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ provider, model });
        out[i] = .{
            .name = preset.name,
            .provider = provider,
            .model = model,
            .thinking_level = thinkingLevelFromName(preset.thinking_level.?).?,
            .ref = ref,
        };
        made += 1;
    }
    return out;
}

// ---------------------------------------------------------------------------
// The preset manager (`src/features/presets/manager.ts`).
// ---------------------------------------------------------------------------

/// Which way the cycle walks.
pub const Direction = enum { forward, backward };

/// What the package does when a preset is applied.
///
/// The package looks the preset up, then the model, then the credential
/// (`src/features/presets/manager.ts:36-57`); pz asks the run for the last
/// two facts and plans the switch here.
pub const Plan = union(enum) {
    /// No preset has that name (`:38-41`).
    unknown: UnknownPreset,
    /// The registry does not know the model (`:43-45`).
    model_missing: MissingModel,
    /// The provider has no credential (`:47-52`).
    no_key: MissingKey,
    /// The switch: the provider, the model and the thinking level together.
    switch_to: SwitchTo,

    pub const UnknownPreset = struct { key: []const u8 };
    pub const MissingModel = struct { key: []const u8, provider: []const u8, model: []const u8 };
    pub const MissingKey = struct { key: []const u8, provider: []const u8, model: []const u8 };
    pub const SwitchTo = struct {
        key: []const u8,
        provider: []const u8,
        model: []const u8,
        /// The spelling the session keeps: `provider/model`.
        ref: []const u8,
        thinking: ThinkingLevel,
    };
};

/// The facts the run knows about a preset's model and provider.
pub const Facts = struct {
    /// The model registry knows `provider/model`.
    model_found: bool,
    /// The provider has a credential.
    has_key: bool,
};

/// The presets of the run and the one that is active
/// (`src/features/presets/manager.ts:11-30`).
pub const Manager = struct {
    presets: []const Preset,
    /// The preset that matches the run's model and thinking level.
    active: ?[]const u8 = null,

    pub fn count(self: *const Manager) usize {
        return self.presets.len;
    }

    /// The name of the preset at `index`, in the order the settings name them.
    pub fn keyAt(self: *const Manager, index: usize) []const u8 {
        return self.presets[index].name;
    }

    /// The preset with that name, or null when there is none.
    pub fn find(self: *const Manager, key: []const u8) ?Preset {
        for (self.presets) |preset| {
            if (std.mem.eql(u8, preset.name, key)) return preset;
        }
        return null;
    }

    /// The preset that matches the run's model and thinking level
    /// (`findKey`, `src/features/presets/manager.ts:96-104`).
    pub fn findKey(self: *const Manager, provider: []const u8, model: []const u8, thinking: ThinkingLevel) ?[]const u8 {
        for (self.presets) |preset| {
            if (std.mem.eql(u8, preset.provider, provider) and
                std.mem.eql(u8, preset.model, model) and
                preset.thinking_level == thinking) return preset.name;
        }
        return null;
    }

    /// Whether the named preset is the one the run is on
    /// (`isActive`, `src/features/presets/manager.ts:32-35`).
    pub fn isActive(self: *const Manager, provider: []const u8, model: []const u8, thinking: ThinkingLevel, key: []const u8) bool {
        const current = self.findKey(provider, model, thinking) orelse return false;
        return std.mem.eql(u8, current, key);
    }

    /// The active preset after a model or thinking-level change
    /// (`sync`, `src/features/presets/manager.ts:37-45`).
    pub fn sync(self: *Manager, provider: []const u8, model: []const u8, thinking: ThinkingLevel) void {
        self.active = self.findKey(provider, model, thinking);
    }

    /// What to do for the named preset (`apply`, `src/features/presets/manager.ts:47-75`).
    pub fn plan(self: *const Manager, key: []const u8, facts: Facts) Plan {
        const preset = self.find(key) orelse return .{ .unknown = .{ .key = key } };
        if (!facts.model_found) {
            return .{ .model_missing = .{ .key = key, .provider = preset.provider, .model = preset.model } };
        }
        if (!facts.has_key) {
            return .{ .no_key = .{ .key = key, .provider = preset.provider, .model = preset.model } };
        }
        return .{ .switch_to = .{
            .key = key,
            .provider = preset.provider,
            .model = preset.model,
            .ref = preset.ref,
            .thinking = preset.thinking_level,
        } };
    }

    /// The preset the cycle lands on (`cycle`, `src/features/presets/manager.ts:77-96`).
    ///
    /// The package walks the presets from the one the run is on and applies
    /// the first that works; pz names the first candidate and lets the caller
    /// apply it.
    pub fn cycleKey(self: *const Manager, current: ?[]const u8, direction: Direction) ?[]const u8 {
        if (self.presets.len == 0) return null;
        const step: isize = if (direction == .forward) 1 else -1;
        var index: isize = -1;
        if (current) |key| {
            for (self.presets, 0..) |preset, i| {
                if (std.mem.eql(u8, preset.name, key)) {
                    index = @intCast(i);
                    break;
                }
            }
        }
        const total: isize = @intCast(self.presets.len);
        const next: isize = if (index == -1)
            (if (direction == .forward) 0 else total - 1)
        else
            @mod(index + step, total);
        return self.presets[@intCast(next)].name;
    }
};

// ---------------------------------------------------------------------------
// The package's texts.
// ---------------------------------------------------------------------------

/// `formatModel` (`src/utils/format.ts:8-10`): `provider/model:thinking`.
pub fn describePreset(buf: []u8, preset: *const Preset) []const u8 {
    if (preset.provider.len == 0 or preset.model.len == 0) return "no-model";
    return std.fmt.bufPrint(buf, "{s}/{s}:{s}", .{
        preset.provider,
        preset.model,
        preset.thinking_level.name(),
    }) catch "no-model";
}

/// The refusal for a preset that has no name (`src/features/presets/manager.ts:38-41`).
pub fn unknownPresetText(buf: []u8, key: []const u8, keys: []const []const u8) []const u8 {
    if (keys.len == 0) {
        return std.fmt.bufPrint(buf, "Unknown preset {s} (none defined)", .{key}) catch "Unknown preset";
    }
    var w = std.Io.Writer.fixed(buf);
    w.print("Unknown preset {s} (available: ", .{key}) catch return "Unknown preset";
    for (keys, 0..) |name, i| {
        if (i > 0) w.writeAll(", ") catch return "Unknown preset";
        w.writeAll(name) catch return "Unknown preset";
    }
    w.writeAll(")") catch return "Unknown preset";
    return w.buffered();
}

/// The refusal for a model the registry does not know (`src/features/presets/manager.ts:43-45`).
pub fn modelNotFoundText(buf: []u8, key: []const u8, provider: []const u8, model: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "Preset {s}: model {s}/{s} not found", .{ key, provider, model }) catch "Preset";
}

/// The refusal for a provider without a credential (`src/features/presets/manager.ts:50-52`).
pub fn noApiKeyText(buf: []u8, key: []const u8, provider: []const u8, model: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "Preset {s}: no API key for {s}/{s}", .{ key, provider, model }) catch "Preset";
}

/// The notice for a preset that was applied (`src/features/presets/manager.ts:64-66`).
pub fn appliedText(buf: []u8, key: []const u8, description: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "Preset: {s} ({s})", .{ key, description }) catch "Preset";
}

/// The notice for a preset whose thinking level the model clamped
/// (`src/features/presets/manager.ts:67-69`).
pub fn clampedText(buf: []u8, key: []const u8, wanted: []const u8, actual: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "Preset {s}: thinking level {s} was clamped to {s}", .{ key, wanted, actual }) catch "Preset";
}

// ---------------------------------------------------------------------------
// The run's published state.
// ---------------------------------------------------------------------------

/// The thinking level a preset names, as the run's own level.
pub fn thinkingLevel(level: ThinkingLevel) args_mod.ThinkingLevel {
    return switch (level) {
        .off => .off,
        .minimal => .minimal,
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
        .max => .max,
    };
}

/// The preset level a run's level stands for, or null when the run's level is
/// not one of the package's (`adaptive` is pz's own).
pub fn thinkingLevelOf(level: args_mod.ThinkingLevel) ?ThinkingLevel {
    return switch (level) {
        .off => .off,
        .minimal => .minimal,
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
        .max => .max,
        .adaptive => null,
    };
}

/// What the run publishes for the slash dispatcher and the picker.
///
/// The run owns the presets; `publish` and `clear` bracket the run, the way
/// `app/simplify_cmd.zig` publishes its availability.
pub const Published = struct {
    /// The package is loaded in this run.
    loaded: bool = false,
    /// The presets the profile's `spark.json` defines.
    presets: []const Preset = &.{},
    /// The editor's settings.
    editor: EditorConfig = .{},
    /// The footer's settings.
    footer: FooterConfig = .{},
    /// The `write` feature is on.
    write: bool = true,
    /// The preset the run is on: the package's `PRESET_CHANGE` payload
    /// (`src/events/preset.ts:5`).
    active: ?[]const u8 = null,
};

var published_state: Published = .{};

/// Publish the run's spark state.
pub fn publish(state: Published) void {
    published_state = state;
}

/// Withdraw the run's spark state, so the next run starts clean.
pub fn clearPublished() void {
    published_state = .{};
}

/// The published state.
pub fn published() Published {
    return published_state;
}

/// The preset the run is on (`PRESET_CHANGE`, `src/events/preset.ts:5`).
pub fn setActive(name: ?[]const u8) void {
    published_state.active = name;
}

// ---------------------------------------------------------------------------
// The notice the startup application leaves for the run.
// ---------------------------------------------------------------------------

var startup_notice_buf: [512]u8 = undefined;
var startup_notice_len: usize = 0;

/// The notice `--preset` left behind (`src/features/presets/index.ts:19-22`,
/// `src/features/presets/manager.ts:38-45`). The run shows it when it starts.
pub fn setStartupNotice(text: []const u8) void {
    const n = @min(text.len, startup_notice_buf.len);
    @memcpy(startup_notice_buf[0..n], text[0..n]);
    startup_notice_len = n;
}

/// The notice `--preset` left behind, or null when there is none.
pub fn startupNotice() ?[]const u8 {
    if (startup_notice_len == 0) return null;
    return startup_notice_buf[0..startup_notice_len];
}
