//! P18: the owner's `pi-spark` 0.23.1 package, native.
//!
//! The package bundles seven features behind one extension
//! (`.pi-ref/packages/pi-spark@0.23.1/index.ts:19-32`). Every text and every
//! rule below is the package's own; the `file:line` citations name the
//! package's files.
//!
//! The owner's profile turns three of them off (the Pi profile inventory,
//! `spark_disabled_features`: `credits`, `recap`, `title`), so those stay
//! off: pz reads their settings and keeps the features disabled, exactly as
//! the package's `loadConfig` does with a `false` value
//! (`src/config/index.ts:33-36`).
const std = @import("std");
const pi_profile = @import("pi_profile.zig");
const spark = @import("spark.zig");

const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// The settings the package reads.
// ---------------------------------------------------------------------------

test "P18 spark keeps the three features the owner turned off off" {
    var fixture: Fixture = .{ .files = &.{
        .{ .path = "/profiles/p/spark.json", .bytes = "{\"credits\":false,\"recap\":false,\"title\":false}" },
    } };
    var profile = try pi_profile.prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();

    const config = try spark.configFromProfile(std.testing.allocator, &profile);
    defer config.deinit(std.testing.allocator);
    try std.testing.expect(!config.credits);
    try std.testing.expect(!config.recap);
    try std.testing.expect(!config.title);
    // The other four features run with their defaults.
    try std.testing.expectEqual(spark.SpinnerPreset.tildes, config.editor.spinner);
    try std.testing.expectEqual(spark.ThinkingIndicator.border, config.editor.thinking_level_indicator);
    try std.testing.expectEqual(spark.StatusPosition.@"inline", config.footer.status_position);
    try std.testing.expect(config.write);
}

test "P18 spark reads the presets of the profile's spark.json" {
    var fixture: Fixture = .{ .files = &.{
        .{ .path = "/profiles/p/spark.json", .bytes = "{\"presets\":{\"deepseek\":{\"provider\":\"hub\",\"model\":\"deepseek-v4.1-flash\",\"thinkingLevel\":\"max\"},\"gpt\":{\"provider\":\"openai-codex\",\"model\":\"gpt-5.5\",\"thinkingLevel\":\"medium\"}}}" },
    } };
    var profile = try pi_profile.prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();

    const config = try spark.configFromProfile(std.testing.allocator, &profile);
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), config.presets.len);
    try std.testing.expectEqualStrings("deepseek", config.presets[0].name);
    try std.testing.expectEqualStrings("hub", config.presets[0].provider);
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", config.presets[0].model);
    try std.testing.expectEqual(spark.ThinkingLevel.max, config.presets[0].thinking_level);
    try std.testing.expectEqualStrings("gpt", config.presets[1].name);
    try std.testing.expectEqual(spark.ThinkingLevel.medium, config.presets[1].thinking_level);
}

test "P18 spark drops the whole preset list when one preset is invalid" {
    // The package validates the presets as one record (`src/features/presets/config.ts:5`),
    // so one bad preset takes the feature's settings with it.
    var fixture: Fixture = .{ .files = &.{
        .{ .path = "/profiles/p/spark.json", .bytes = "{\"presets\":{\"good\":{\"provider\":\"hub\",\"model\":\"m\",\"thinkingLevel\":\"high\"},\"bad\":{\"provider\":\"hub\",\"model\":\"m\",\"thinkingLevel\":\"turbo\"}}}" },
    } };
    var profile = try pi_profile.prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();

    const config = try spark.configFromProfile(std.testing.allocator, &profile);
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), config.presets.len);
}

test "P18 spark falls back to the defaults for an unknown selection" {
    var fixture: Fixture = .{ .files = &.{
        .{ .path = "/profiles/p/spark.json", .bytes = "{\"editor\":{\"spinner\":\"nope\",\"thinkingLevelIndicator\":\"full\"},\"footer\":{\"statusPosition\":\"right\"}}" },
    } };
    var profile = try pi_profile.prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();

    const config = try spark.configFromProfile(std.testing.allocator, &profile);
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(spark.SpinnerPreset.tildes, config.editor.spinner);
    try std.testing.expectEqual(spark.ThinkingIndicator.border, config.editor.thinking_level_indicator);
    try std.testing.expectEqual(spark.StatusPosition.@"inline", config.footer.status_position);
}

test "P18 spark reads the editor spinner and the footer status position" {
    var fixture: Fixture = .{ .files = &.{
        .{ .path = "/profiles/p/spark.json", .bytes = "{\"editor\":{\"spinner\":\"dots\",\"thinkingLevelIndicator\":\"model\"},\"footer\":{\"statusPosition\":\"below\"}}" },
    } };
    var profile = try pi_profile.prepare(std.testing.allocator, input, fixture.reader());
    defer profile.deinit();

    const config = try spark.configFromProfile(std.testing.allocator, &profile);
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(spark.SpinnerPreset.dots, config.editor.spinner);
    try std.testing.expectEqual(spark.ThinkingIndicator.model, config.editor.thinking_level_indicator);
    try std.testing.expectEqual(spark.StatusPosition.below, config.footer.status_position);
}

// ---------------------------------------------------------------------------
// The preset manager (`src/features/presets/manager.ts`).
// ---------------------------------------------------------------------------

const two_presets = [_]spark.Preset{
    .{ .name = "deepseek", .provider = "hub", .model = "deepseek-v4.1-flash", .thinking_level = .max, .ref = "hub/deepseek-v4.1-flash" },
    .{ .name = "gpt", .provider = "openai-codex", .model = "gpt-5.5", .thinking_level = .medium, .ref = "openai-codex/gpt-5.5" },
};

test "P18 spark describes a preset as provider, model and thinking level" {
    // `formatModel` (`src/utils/format.ts:8-10`).
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("hub/deepseek-v4.1-flash:max", spark.describePreset(&buf, &two_presets[0]));
    try std.testing.expectEqualStrings("openai-codex/gpt-5.5:medium", spark.describePreset(&buf, &two_presets[1]));
}

test "P18 spark names an unknown preset the way the package does" {
    // `src/features/presets/manager.ts:38-41`.
    var buf: [256]u8 = undefined;
    const text = spark.unknownPresetText(&buf, "nope", &.{ "deepseek", "gpt" });
    try std.testing.expectEqualStrings("Unknown preset nope (available: deepseek, gpt)", text);

    const empty = spark.unknownPresetText(&buf, "nope", &.{});
    try std.testing.expectEqualStrings("Unknown preset nope (none defined)", empty);
}

test "P18 spark names the model and the key a preset cannot use" {
    // `src/features/presets/manager.ts:43-45` and `:50-52`.
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Preset deepseek: model hub/nope not found",
        spark.modelNotFoundText(&buf, "deepseek", "hub", "nope"),
    );
    try std.testing.expectEqualStrings(
        "Preset deepseek: no API key for hub/deepseek-v4.1-flash",
        spark.noApiKeyText(&buf, "deepseek", "hub", "deepseek-v4.1-flash"),
    );
}

test "P18 spark reports the preset it applied and the level it clamped" {
    // `src/features/presets/manager.ts:64-70`.
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Preset: deepseek (hub/deepseek-v4.1-flash:max)",
        spark.appliedText(&buf, "deepseek", "hub/deepseek-v4.1-flash:max"),
    );
    try std.testing.expectEqualStrings(
        "Preset deepseek: thinking level max was clamped to high",
        spark.clampedText(&buf, "deepseek", "max", "high"),
    );
}

test "P18 spark plans the provider, the model and the thinking level together" {
    var manager = spark.Manager{ .presets = &two_presets };
    const plan = manager.plan("gpt", .{ .model_found = true, .has_key = true });
    switch (plan) {
        .switch_to => |s| {
            try std.testing.expectEqualStrings("gpt", s.key);
            try std.testing.expectEqualStrings("openai-codex", s.provider);
            try std.testing.expectEqualStrings("gpt-5.5", s.model);
            try std.testing.expectEqualStrings("openai-codex/gpt-5.5", s.ref);
            try std.testing.expectEqual(spark.ThinkingLevel.medium, s.thinking);
        },
        else => return error.UnexpectedPlan,
    }
}

test "P18 spark refuses a preset the registry does not know" {
    var manager = spark.Manager{ .presets = &two_presets };
    const plan = manager.plan("gpt", .{ .model_found = false, .has_key = true });
    switch (plan) {
        .model_missing => |m| {
            try std.testing.expectEqualStrings("gpt", m.key);
            try std.testing.expectEqualStrings("openai-codex", m.provider);
            try std.testing.expectEqualStrings("gpt-5.5", m.model);
        },
        else => return error.UnexpectedPlan,
    }
    const keyed = manager.plan("gpt", .{ .model_found = true, .has_key = false });
    switch (keyed) {
        .no_key => |m| try std.testing.expectEqualStrings("gpt", m.key),
        else => return error.UnexpectedPlan,
    }
    const unknown = manager.plan("nope", .{ .model_found = true, .has_key = true });
    switch (unknown) {
        .unknown => |u| try std.testing.expectEqualStrings("nope", u.key),
        else => return error.UnexpectedPlan,
    }
}

test "P18 spark finds the preset that matches the run's model and thinking level" {
    // `findKey` (`src/features/presets/manager.ts:96-104`).
    var manager = spark.Manager{ .presets = &two_presets };
    try std.testing.expectEqualStrings("deepseek", manager.findKey("hub", "deepseek-v4.1-flash", .max).?);
    try std.testing.expectEqualStrings("gpt", manager.findKey("openai-codex", "gpt-5.5", .medium).?);
    try std.testing.expect(manager.findKey("hub", "deepseek-v4.1-flash", .high) == null);
    try std.testing.expect(manager.findKey("hub", "other", .max) == null);
}

test "P18 spark cycles the presets forward and backward" {
    // `cycle` (`src/features/presets/manager.ts:73-92`).
    var manager = spark.Manager{ .presets = &two_presets };
    try std.testing.expectEqualStrings("gpt", manager.cycleKey("deepseek", .forward).?);
    try std.testing.expectEqualStrings("deepseek", manager.cycleKey("gpt", .forward).?);
    try std.testing.expectEqualStrings("deepseek", manager.cycleKey("gpt", .backward).?);
    try std.testing.expectEqualStrings("gpt", manager.cycleKey("deepseek", .backward).?);
    // No preset matches the run: forward starts at the first, backward at the last.
    try std.testing.expectEqualStrings("deepseek", manager.cycleKey(null, .forward).?);
    try std.testing.expectEqualStrings("gpt", manager.cycleKey(null, .backward).?);
}

// ---------------------------------------------------------------------------
// The fixture: a profile directory with one file in it.
// ---------------------------------------------------------------------------

const Fixture = struct {
    const File = struct { path: []const u8, bytes: []const u8 };
    files: []const File = &.{},
    fn read(ctx: *anyopaque, alloc: Allocator, path: []const u8, max: usize) pi_profile.ReadError!?[]u8 {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        for (self.files) |file| {
            if (std.mem.eql(u8, file.path, path)) {
                if (file.bytes.len > max) return error.TooLarge;
                return try alloc.dupe(u8, file.bytes);
            }
        }
        return null;
    }
    fn reader(self: *Fixture) pi_profile.Reader {
        return .{ .context = self, .readFn = read };
    }
};

const input: pi_profile.Input = .{ .profile_dir = "/profiles/p", .home_dir = "/home/user", .project_dir = "/projects/p" };
