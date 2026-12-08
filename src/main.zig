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

/// `std.log` goes through `iog.stderrWrite`, so while a TUI owns the terminal
/// a warning is drawn as a transcript line instead of landing in its frame.
pub const std_options: std.Options = .{ .logFn = log };

/// The text of `std.log.defaultLog` (`warning(scope): message`), without its
/// colours. Before main stored the Io, or when the line cannot be built or
/// written, the default handler writes it, as it did before this one.
fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (!iog.ready()) return std.log.defaultLog(level, scope, format, args);
    const prefix = comptime level.asText() ++ (if (scope == .default) "" else "(" ++ @tagName(scope) ++ ")") ++ ": ";
    const a = std.heap.smp_allocator;
    const line = std.fmt.allocPrint(a, prefix ++ format ++ "\n", args) catch
        return std.log.defaultLog(level, scope, format, args);
    defer a.free(line);
    iog.stderrWrite(line) catch return std.log.defaultLog(level, scope, format, args);
}

pub fn main(init: std.process.Init) !void {
    iog.init(init.io);
    try app.run(init);
}
