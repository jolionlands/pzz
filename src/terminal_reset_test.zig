//! Tests for `terminal_reset.zig`: the bytes a panic writes to put the terminal back.
const std = @import("std");
const terminal_reset = @import("terminal_reset.zig");

test "R38 a panic turns every mode the TUI sets back off" {
    // The owner's `/model` crash (11-08) left mouse reporting on, and the shell
    // prompt then printed an escape code for every mouse move.
    for ([_][]const u8{ "\x1b[?1000l", "\x1b[?1002l", "\x1b[?1003l", "\x1b[?1006l", "\x1b[?1004l", "\x1b[?2004l", "\x1b[<u", "\x1b[?25h" }) |off| {
        try std.testing.expect(std.mem.indexOf(u8, terminal_reset.sequence, off) != null);
    }
    // The alternate screen is left alone: in the inline layout leaving it
    // would move the cursor, and the trace must print where the user looks.
    try std.testing.expect(std.mem.indexOf(u8, terminal_reset.sequence, "?1049") == null);
}
