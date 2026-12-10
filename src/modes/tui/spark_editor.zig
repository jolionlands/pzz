//! The editor of the owner's `pi-spark` 0.23.1 package.
//!
//! The package replaces Pi's editor with one that draws a working indicator
//! and the current model on the top border
//! (`.pi-ref/packages/pi-spark@0.23.1/src/features/editor/index.ts:100-124`):
//!
//!   * the left side is the spinner and the working message, joined by a
//!     space (`getLeft`, `:73-81`);
//!   * the right side is the active preset and the model, joined by a
//!     dimmed " · " (`getRight`, `:83-92`);
//!   * the model is `provider/model:thinking` (`src/utils/format.ts:8`);
//!   * the working messages are "Thinking", "Streaming" and "Running tools"
//!     (`:146-170`).
//!
//! The module is pure: it holds the spinner frames, the working messages and
//! the text of the border's right side.
const std = @import("std");

/// The spinner the editor shows (`src/features/editor/config.ts:3`).
pub const SpinnerPreset = enum { dots, lights, tildes, pulse };

/// The spinner frames of every preset (`src/features/editor/spinner.ts:7-30`).
pub fn frames(preset: SpinnerPreset) []const []const u8 {
    return switch (preset) {
        .dots => &.{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
        .lights => &.{ "○", "●" },
        .tildes => &.{ "∼", "≈", "≋", "≈", "∼" },
        .pulse => &.{ "·", "•", "●", "•", "·" },
    };
}

/// The frame the spinner shows at `index` (`getFrame`,
/// `src/features/editor/spinner.ts:60-64`).
pub fn frame(preset: SpinnerPreset, index: usize) []const u8 {
    const all = frames(preset);
    if (all.len == 0) return "";
    return all[index % all.len];
}

/// The working messages the package shows (`src/features/editor/index.ts:146-170`).
pub const working_thinking = "Thinking";
pub const working_streaming = "Streaming";
pub const working_tools = "Running tools";

/// The text of the border's right side: the active preset and the model
/// (`getRight`, `src/features/editor/index.ts:83-92`).
///
/// The preset comes first, in bold, and the model after it; the two are
/// joined by a dimmed " · ".
pub fn rightText(buf: []u8, preset: ?[]const u8, provider: []const u8, model: []const u8, thinking: []const u8) []const u8 {
    var model_buf: [192]u8 = undefined;
    const model_text = formatModel(&model_buf, provider, model, thinking);
    if (preset) |name| {
        if (name.len == 0) return std.fmt.bufPrint(buf, "{s}", .{model_text}) catch model_text;
        return std.fmt.bufPrint(buf, "{s} · {s}", .{ name, model_text }) catch model_text;
    }
    return std.fmt.bufPrint(buf, "{s}", .{model_text}) catch model_text;
}

/// The model of the border: `provider/model:thinking`, or "no-model"
/// (`formatModel`, `src/utils/format.ts:8-10`).
pub fn formatModel(buf: []u8, provider: []const u8, ref: []const u8, thinking: []const u8) []const u8 {
    // pz keeps a picked model as its `provider/id` reference, and the
    // package formats the provider and the model's own id: a pick of a hub
    // lane read `hub/hub/host/lane`.
    const own = ref.len > provider.len + 1 and std.mem.startsWith(u8, ref, provider) and ref[provider.len] == '/';
    const model = if (own) ref[provider.len + 1 ..] else ref;
    if (provider.len == 0 or model.len == 0) return "no-model";
    if (thinking.len == 0) return std.fmt.bufPrint(buf, "{s}/{s}", .{ provider, model }) catch "no-model";
    return std.fmt.bufPrint(buf, "{s}/{s}:{s}", .{ provider, model, thinking }) catch "no-model";
}

const testing = std.testing;

test "P18 spark editor names the spinner frames the package shows" {
    try testing.expectEqualStrings("⠋", frame(.dots, 0));
    try testing.expectEqualStrings("⠏", frame(.dots, 9));
    try testing.expectEqualStrings("⠋", frame(.dots, 10));
    try testing.expectEqualStrings("○", frame(.lights, 0));
    try testing.expectEqualStrings("●", frame(.lights, 1));
    try testing.expectEqualStrings("∼", frame(.tildes, 0));
    try testing.expectEqualStrings("≋", frame(.tildes, 2));
    try testing.expectEqualStrings("·", frame(.pulse, 0));
    try testing.expectEqualStrings("●", frame(.pulse, 2));
}

test "P18 spark editor names the model the way the package does" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("hub/deepseek-v4.1-flash:max", formatModel(&buf, "hub", "deepseek-v4.1-flash", "max"));
    try testing.expectEqualStrings("hub/deepseek-v4.1-flash", formatModel(&buf, "hub", "deepseek-v4.1-flash", ""));
    try testing.expectEqualStrings("no-model", formatModel(&buf, "", "", "high"));
}

test "the border names a picked model reference once: provider, then the model's own id" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("hub/host/lane:xhigh", formatModel(&buf, "hub", "hub/host/lane", "xhigh"));
    try testing.expectEqualStrings("hub/host/lane", formatModel(&buf, "hub", "host/lane", ""));
    // Another provider's prefix, or a name that only starts like the
    // provider, is the model's own.
    try testing.expectEqualStrings("cloud/hub/host/lane", formatModel(&buf, "cloud", "hub/host/lane", ""));
    try testing.expectEqualStrings("hub/hubx/lane", formatModel(&buf, "hub", "hubx/lane", ""));
    try testing.expectEqualStrings("hub/hub/", formatModel(&buf, "hub", "hub/", ""));
}

test "P18 spark editor puts the active preset before the model" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "deepseek · hub/deepseek-v4.1-flash:max",
        rightText(&buf, "deepseek", "hub", "deepseek-v4.1-flash", "max"),
    );
    try testing.expectEqualStrings(
        "hub/deepseek-v4.1-flash:max",
        rightText(&buf, null, "hub", "deepseek-v4.1-flash", "max"),
    );
}
