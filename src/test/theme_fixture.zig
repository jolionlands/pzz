//! A theme file for the tests.
//!
//! A theme file has to have every colour token pi requires, so a test that
//! writes one builds it from the list of the tokens. A theme file that
//! leaves one of them out is refused, so a fixture with a colour or two is
//! not a theme file any more.
const std = @import("std");

/// The colour tokens pi requires a theme file to define.
const tokens = [_][]const u8{
    "accent",
    "border",
    "borderAccent",
    "borderMuted",
    "success",
    "error",
    "warning",
    "muted",
    "dim",
    "text",
    "thinkingText",
    "selectedBg",
    "userMessageBg",
    "userMessageText",
    "customMessageBg",
    "customMessageText",
    "customMessageLabel",
    "toolPendingBg",
    "toolSuccessBg",
    "toolErrorBg",
    "toolTitle",
    "toolOutput",
    "mdHeading",
    "mdLink",
    "mdLinkUrl",
    "mdCode",
    "mdCodeBlock",
    "mdCodeBlockBorder",
    "mdQuote",
    "mdQuoteBorder",
    "mdHr",
    "mdListBullet",
    "toolDiffAdded",
    "toolDiffRemoved",
    "toolDiffContext",
    "syntaxComment",
    "syntaxKeyword",
    "syntaxFunction",
    "syntaxVariable",
    "syntaxString",
    "syntaxNumber",
    "syntaxType",
    "syntaxOperator",
    "syntaxPunctuation",
    "thinkingOff",
    "thinkingMinimal",
    "thinkingLow",
    "thinkingMedium",
    "thinkingHigh",
    "thinkingXhigh",
    "bashMode",
};

/// A theme file with every colour token pi requires.
///
/// The name is the one the theme is known by. An override is the raw JSON
/// of the value of a colour: `"#010203"`, `42` or `""`. A token that is not
/// overridden has the colour `#010203`.
///
/// The caller owns the string.
pub fn themeJson(
    alloc: std.mem.Allocator,
    name: []const u8,
    overrides: []const [2][]const u8,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.print(alloc, "{{\"name\":\"{s}\",\"colors\":{{", .{name});
    var first = true;
    for (tokens) |token| {
        var value: []const u8 = "\"#010203\"";
        for (overrides) |over| {
            if (std.mem.eql(u8, over[0], token)) value = over[1];
        }
        if (!first) try buf.appendSlice(alloc, ",");
        first = false;
        try buf.print(alloc, "\"{s}\":{s}", .{ token, value });
    }
    try buf.appendSlice(alloc, "}}");
    return buf.toOwnedSlice(alloc);
}
