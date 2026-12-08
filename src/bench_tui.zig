//! IR-6 long-transcript workload. Run with `zig build bench-tui -Dgit-hash=dev`.
const std = @import("std");
const iog = @import("iog");
const Ui = @import("modes/tui/harness.zig").Ui;
const TestBuf = @import("modes/tui/test_buf.zig").TestBuf;

pub fn main(init: std.process.Init) !void {
    iog.init(init.io);
    const history = 5000;
    const frames = 200;
    var ui = try Ui.initFull(init.gpa, 100, 32, "model", "provider", "/bench", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    ui.panels.run_state = .streaming;
    var text: [64]u8 = undefined;
    for (0..history) |i| {
        try ui.tr.infoText(try std.fmt.bufPrint(&text, "history message {d}", .{i}));
    }
    try ui.tr.appendSeqAt(history + 1, .{ .text = "answer:" }, 0);

    const bytes = try init.gpa.alloc(u8, 2 * 1024 * 1024);
    defer init.gpa.free(bytes);
    var out = TestBuf.init(bytes);
    try ui.draw(&out);
    var elapsed: [frames]u64 = undefined;
    var total_ns: u64 = 0;
    var largest: usize = 0;
    for (&elapsed, 0..) |*sample, i| {
        out.clear();
        const before = std.Io.Clock.now(.awake, init.io);
        try ui.tr.appendSeqAt(history + 2 + i, .{ .text = " xy" }, 0);
        try ui.draw(&out);
        sample.* = @intCast(before.durationTo(std.Io.Clock.now(.awake, init.io)).nanoseconds);
        total_ns += sample.*;
        largest = @max(largest, out.len);
    }
    std.mem.sort(u64, &elapsed, {}, std.sort.asc(u64));
    const mean = total_ns / frames;
    std.debug.print("TUI: {d} history blocks, {d} frames, mean {d} us, median {d} us, p95 {d} us, max {d} bytes/frame\n", .{
        history, frames, mean / 1000, elapsed[frames / 2] / 1000, elapsed[frames * 95 / 100 - 1] / 1000, largest,
    });
    if (mean >= 8 * std.time.ns_per_ms or largest > 2048) return error.FrameBudgetExceeded;
}
