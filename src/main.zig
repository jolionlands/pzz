//! Entry point.
const std = @import("std");
const app = @import("app.zig");
const iog = @import("iog");
const terminal_reset = @import("terminal_reset.zig");

/// A panic puts the terminal back before the trace prints: the TUI may have
/// left mouse reporting, bracketed paste, the Kitty keyboard flags or a hidden
/// cursor on, and a shell prompt under mouse reporting prints an escape code
/// for every mouse move (the owner's `/model` crash, 11-08).
pub const panic = std.debug.FullPanic(panicRestoringTerminal);

fn panicRestoringTerminal(msg: []const u8, first_trace_addr: ?usize) noreturn {
    terminal_reset.write();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !void {
    iog.init(init.io);
    try app.run(init);
}
