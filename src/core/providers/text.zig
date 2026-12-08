//! Port of Pi 1.4.0 `pi-ai/dist/utils/text.js`. Results are allocated with `a` (use an arena).
const std = @import("std");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;

/// `contentText`: the text parts of `parts` joined with `sep` (Pi default "\n").
pub fn contentText(a: Allocator, parts: []const api.Part, sep: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    for (parts) |p| switch (p) {
        .text => |t| {
            if (!first) try out.appendSlice(a, sep);
            first = false;
            try out.appendSlice(a, t);
        },
        else => {},
    };
    return out.toOwnedSlice(a);
}

/// `getSystemMessageText`: content, then non-null section values; empties dropped; `\n\n` joined.
pub fn getSystemMessageText(a: Allocator, msg: api.Msg) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const head = try contentText(a, msg.parts, "\n");
    defer a.free(head);
    try appendPart(a, &out, head);
    for (msg.sections) |s| if (s.text) |t| try appendPart(a, &out, t);
    return out.toOwnedSlice(a);
}

fn appendPart(a: Allocator, out: *std.ArrayList(u8), part: []const u8) Allocator.Error!void {
    if (part.len == 0) return;
    if (out.items.len > 0) try out.appendSlice(a, "\n\n");
    try out.appendSlice(a, part);
}

/// `renderSystemMessageUpdate`: a later system message for mid-conversation APIs.
pub fn renderSystemMessageUpdate(a: Allocator, msg: api.Msg) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const head = try contentText(a, msg.parts, "\n");
    defer a.free(head);
    try appendPart(a, &out, head);
    for (msg.sections) |s| {
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        if (s.text) |t| {
            try out.print(a, "Updated system prompt section \"{s}\":\n\n{s}", .{ s.name, t });
        } else {
            try out.print(a, "Removed system prompt section \"{s}\".", .{s.name});
        }
    }
    return out.toOwnedSlice(a);
}
