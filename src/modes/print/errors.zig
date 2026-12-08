//! Print mode error types and result union.
const std = @import("std");
const core = @import("../../core.zig");

pub const Err = error{
    PromptWrite,
    ProviderStart,
    StreamRead,
    OutputFormat,
    EventWrite,
    OutputFlush,
};

pub const Result = union(enum) {
    ok,
    stop: core.providers.StopReason,
};

pub const Exit = struct {
    code: u8,
    msg: []const u8,
};

pub fn mapErr(err: Err) Exit {
    return switch (err) {
        error.PromptWrite => .{ .code = 10, .msg = "print: failed to persist prompt" },
        error.ProviderStart => .{ .code = 11, .msg = "print: provider failed to start stream" },
        error.StreamRead => .{ .code = 12, .msg = "print: provider stream read failed" },
        error.OutputFormat => .{ .code = 13, .msg = "print: failed to format output event" },
        error.EventWrite => .{ .code = 14, .msg = "print: failed to persist stream event" },
        error.OutputFlush => .{ .code = 15, .msg = "print: failed to flush formatted output" },
    };
}

/// Pi v1.4.0 `dist/modes/print-mode.js:126-128`: a response that stopped at the model's output
/// token limit prints this warning after the text it produced, and the run exits 1.
pub const truncated_msg = "Response was truncated: the model reached its output token limit.";

pub fn mapProfileResult(result: Result, pi: bool) ?Exit {
    if (!pi) return mapResult(result);
    return switch (result) {
        .ok => null,
        .stop => |reason| switch (reason) {
            .err => .{ .code = 1, .msg = "Request error" },
            .canceled => .{ .code = 1, .msg = "Request aborted" },
            .max_out => .{ .code = 1, .msg = truncated_msg },
            .done, .tool => null,
        },
    };
}

test "pi 1.4.0 print truncation: a length stop exits 1 with the token-limit warning" {
    // Pi v1.4.0 `dist/modes/print-mode.js:126-128`:
    //     if (assistantMsg.stopReason === "length") {
    //         console.error("Response was truncated: the model reached its output token limit.");
    //         exitCode = 1;
    //     }
    // The check sits in the `mode === "text"` branch after the text is written, and it is the last
    // decision of the run, so the exit status is 1 and the warning is the whole message.
    const exit = mapProfileResult(.{ .stop = .max_out }, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), exit.code);
    try std.testing.expectEqualStrings("Response was truncated: the model reached its output token limit.", exit.msg);
    // A completed response and a tool handoff still exit 0.
    try std.testing.expect(mapProfileResult(.{ .stop = .done }, true) == null);
    try std.testing.expect(mapProfileResult(.{ .stop = .tool }, true) == null);
}

test "c05b print Pi exits error and abort and truncation 1; native keeps codes" {
    // Pi dist/modes/print-mode.js: lastAssistant.stopReason error/aborted -> exit 1, and v1.4.0
    // adds length -> exit 1 (:126-128).
    const trunc = mapProfileResult(.{ .stop = .max_out }, true).?;
    try std.testing.expectEqual(@as(u8, 1), trunc.code);
    const err = mapProfileResult(.{ .stop = .err }, true).?;
    const abort = mapProfileResult(.{ .stop = .canceled }, true).?;
    const text = try std.fmt.allocPrint(std.testing.allocator, "{d}:{s};{d}:{s}", .{ err.code, err.msg, abort.code, abort.msg });
    defer std.testing.allocator.free(text);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "1:Request error;1:Request aborted"
    ).expectEqual(text);
    try std.testing.expectEqual(@as(u8, 16), mapResult(.{ .stop = .max_out }).?.code);
    try std.testing.expectEqual(@as(u8, 18), mapResult(.{ .stop = .canceled }).?.code);
    try std.testing.expectEqual(@as(u8, 19), mapResult(.{ .stop = .err }).?.code);
}

pub fn mapResult(result: Result) ?Exit {
    return switch (result) {
        .ok => null,
        .stop => |reason| switch (reason) {
            .done => null,
            .max_out => .{ .code = 16, .msg = "print: provider stopped at max output" },
            .tool => .{ .code = 17, .msg = "print: provider stopped for tool handoff" },
            .canceled => .{ .code = 18, .msg = "print: provider stream canceled" },
            .err => .{ .code = 19, .msg = "print: provider reported terminal error" },
        },
    };
}

