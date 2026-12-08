//! The footer of the owner's `pi-spark` 0.23.1 package.
//!
//! The package replaces Pi's two-line footer with one line
//! (`.pi-ref/packages/pi-spark@0.23.1/src/features/footer/index.ts:33-43`):
//!
//!   * the left side is the working directory, the git branch and the session
//!     name, joined by " · " (`getLeft`, `:45-52`);
//!   * the right side is the extension statuses, the cost and the context
//!     usage, joined by " · " (`getRight`, `:54-60`);
//!   * the statuses can move to a line below the rest
//!     (`statusPosition`, `src/features/footer/config.ts:3`).
//!
//! The renderer fits the path, branch and name into the available columns.
const std = @import("std");

/// Where the extension statuses show (`src/features/footer/config.ts:3`).
///
/// The first value is spelled `inline`, which is a Zig keyword, so the field
/// carries it in quotes; `@tagName` still spells it `inline`.
pub const StatusPosition = enum { @"inline", below };

/// The context usage of the run (`formatContextUsage`,
/// `src/utils/format.ts:19-25`).
pub const Context = struct {
    tokens: ?u64 = null,
    window: ?u64 = null,
    /// The share of the window the context uses, in percent.
    percent: ?f64 = null,
};

/// The facts the footer shows.
pub const Facts = struct {
    /// The working directory, already in the form the footer shows.
    cwd: []const u8 = "",
    /// The git branch.
    branch: []const u8 = "",
    /// The session name.
    session_name: []const u8 = "",
    /// The extension statuses, already sorted by their key.
    statuses: []const []const u8 = &.{},
    /// The cost of the session, in 1/100000 of a dollar.
    cost_micents: u64 = 0,
    /// The context usage.
    context: ?Context = null,
};

/// The separator the package joins the parts with (`getLeft`, `getRight`).
pub const separator = " · ";

/// The right side of the footer: the statuses, the cost and the context usage
/// (`getRight`, `src/features/footer/index.ts:54-60`).
pub fn rightText(buf: []u8, facts: Facts) []const u8 {
    var cost_buf: [32]u8 = undefined;
    var ctx_buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(buf);
    var first = true;
    for (facts.statuses) |status| {
        if (!first) w.writeAll(separator) catch return buf[0..0];
        w.writeAll(status) catch return buf[0..0];
        first = false;
    }
    if (costText(&cost_buf, facts.cost_micents)) |cost| {
        if (!first) w.writeAll(separator) catch return buf[0..0];
        w.writeAll(cost) catch return buf[0..0];
        first = false;
    }
    if (facts.context) |context| {
        const text = contextText(&ctx_buf, context);
        if (!first) w.writeAll(separator) catch return buf[0..0];
        w.writeAll(text) catch return buf[0..0];
        first = false;
    }
    return w.buffered();
}

/// The cost of the session (`getStyledCostText`,
/// `src/features/footer/index.ts:71-80`).
///
/// The package hides a cost below half a millicent, because it would render
/// as `$0.000`.
pub fn costText(buf: []u8, micents: u64) ?[]const u8 {
    if (micents < 50) return null;
    const dollars = micents / 100_000;
    // A micent is 1/100000 of a dollar, so a thousandth of a dollar is 100
    // of them.
    const thousandths = (micents % 100_000) / 100;
    return std.fmt.bufPrint(buf, "${d}.{d:0>3}", .{ dollars, thousandths }) catch null;
}

/// Whether the cost is past the package's warning threshold (twenty
/// dollars, `src/features/footer/index.ts:78`).
pub fn costIsHigh(micents: u64) bool {
    return micents > 20 * 100_000;
}

/// The context usage (`formatContextUsage`, `src/utils/format.ts:19-25`).
pub fn contextText(buf: []u8, context: Context) []const u8 {
    var tokens_buf: [32]u8 = undefined;
    var window_buf: [32]u8 = undefined;
    var percent_buf: [32]u8 = undefined;
    const tokens = if (context.tokens) |value| formatTokens(&tokens_buf, value) else "?";
    const window = if (context.window) |value| formatTokens(&window_buf, value) else "?";
    const percent = if (context.percent) |value|
        std.fmt.bufPrint(&percent_buf, "{d:.1}%", .{value}) catch "?"
    else
        "?";
    return std.fmt.bufPrint(buf, "{s}/{s} ({s})", .{ tokens, window, percent }) catch "?";
}

/// The token count the package shows (`formatTokens`,
/// `src/utils/format.ts:12-17`).
pub fn formatTokens(buf: []u8, count: u64) []const u8 {
    if (count < 1_000) return std.fmt.bufPrint(buf, "{d}", .{count}) catch "0";
    if (count < 10_000) return std.fmt.bufPrint(buf, "{d:.1}K", .{@as(f64, @floatFromInt(count)) / 1000.0}) catch "0";
    if (count < 1_000_000) return std.fmt.bufPrint(buf, "{d}K", .{@divTrunc(count, 1000)}) catch "0";
    if (count < 10_000_000) return std.fmt.bufPrint(buf, "{d:.1}M", .{@as(f64, @floatFromInt(count)) / 1_000_000.0}) catch "0";
    return std.fmt.bufPrint(buf, "{d}M", .{@divTrunc(count, 1_000_000)}) catch "0";
}

/// The separator the package uses between the statuses
/// (`getStatusesText`, `src/features/footer/index.ts:62-69`).
pub fn statusesText(buf: []u8, statuses: []const []const u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    for (statuses, 0..) |status, i| {
        if (i > 0) w.writeAll(separator) catch return buf[0..0];
        w.writeAll(status) catch return buf[0..0];
    }
    return w.buffered();
}

const testing = std.testing;

test "P18 spark footer hides a cost below half a millicent" {
    var buf: [64]u8 = undefined;
    try testing.expect(costText(&buf, 0) == null);
    try testing.expect(costText(&buf, 49) == null);
    try testing.expectEqualStrings("$0.001", costText(&buf, 100).?);
    try testing.expectEqualStrings("$1.234", costText(&buf, 123_456).?);
    try testing.expect(costIsHigh(20 * 100_000 + 1));
    try testing.expect(!costIsHigh(20 * 100_000));
}

test "P18 spark footer names the context usage the way the package does" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "12K/128K (9.6%)",
        contextText(&buf, .{ .tokens = 12_345, .window = 128_000, .percent = 9.6 }),
    );
    try testing.expectEqualStrings("?/? (?)", contextText(&buf, .{}));
}

test "P18 spark footer counts the tokens the way the package does" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("999", formatTokens(&buf, 999));
    try testing.expectEqualStrings("1.0K", formatTokens(&buf, 1_000));
    try testing.expectEqualStrings("9.9K", formatTokens(&buf, 9_900));
    try testing.expectEqualStrings("10K", formatTokens(&buf, 10_000));
    try testing.expectEqualStrings("999K", formatTokens(&buf, 999_999));
    try testing.expectEqualStrings("1.0M", formatTokens(&buf, 1_000_000));
    try testing.expectEqualStrings("10M", formatTokens(&buf, 10_000_000));
}
