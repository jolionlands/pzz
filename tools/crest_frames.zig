//! Dev tool: the startup crest's intro as ANSI truecolor text, for looking at
//! the frames outside the TUI (`zig build crest-frames -Dcrest-frames-dir=<dir>`).
//!
//! For each case it writes `<out dir>/crest-<w>x<h>[-light].ans`: ten frames
//! across `t = 0 .. 9/10` and the settled frame (`t = 1`), each under one plain
//! marker line `--- <caption> ---`. The frames come from
//! `src/modes/tui/crest.zig`, the same code the TUI draws; nothing of this is
//! part of the `pz` binary.
//!
//! The light case draws with the light theme's text colours (`theme.zig`
//! `light`: accent #2aa198, muted #93a1a1, dim #b0b0b0, the terminal's own
//! text colour) on its background (#fdf6e3): every row is painted to the full
//! width, so an ANSI renderer with a dark default shows what a light terminal
//! shows.
const std = @import("std");
const crest = @import("crest");

const Case = struct {
    w: usize,
    h: usize,
    light: bool = false,
};

/// The wide tier at 120x40, the medium one at 80x24, the narrowest medium
/// width (44) and the one-line tier (40); then 80x24 on a light terminal.
const cases = [_]Case{
    .{ .w = 120, .h = 40 },
    .{ .w = 80, .h = 24 },
    .{ .w = 44, .h = 24 },
    .{ .w = 40, .h = 24 },
    .{ .w = 80, .h = 24, .light = true },
};

const version = "pz v0.1.8 (b5demo1)";
const info = "~/Development/pz \u{00b7} 01a1b52b";
const model = "hub01/qwen4-35b-a3b";
const thinking = "high";

const light_ink: crest.Ink = .{
    .title = .{ .rgb = 0x2aa198 },
    .sub = .{ .rgb = 0x93a1a1 },
    .run = .{ .rgb = 0xb0b0b0 },
    // The light theme's text is the terminal's own colour; the dump stands
    // in solarized base00 for it.
    .value = .{ .rgb = 0x657b83 },
    .light = true,
};
const light_bg: u24 = 0xfdf6e3;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const argv = try init.minimal.args.toSlice(alloc);
    defer alloc.free(argv);
    const out_dir_path: []const u8 = if (argv.len > 1) argv[1] else "zig-out/crest-frames";

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, out_dir_path);
    var out_dir = try cwd.openDir(init.io, out_dir_path, .{});
    defer out_dir.close(init.io);

    for (cases) |case| {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "crest-{d}x{d}{s}.ans", .{ case.w, case.h, if (case.light) "-light" else "" });
        var text: std.Io.Writer.Allocating = .init(alloc);
        defer text.deinit();
        const steps = 10;
        for (0..steps + 1) |step| {
            const t: f32 = if (step == steps) 1.0 else @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
            try text.writer.print("--- crest {d}x{d}{s} tier={s} t={d:.3} ({d} ms) frame {d}/{d}{s} ---\n", .{
                case.w,
                case.h,
                if (case.light) " light" else "",
                @tagName(crest.tierFor(case.w, case.h)),
                t,
                @as(u32, @intFromFloat(t * 1800.0)),
                step + 1,
                steps + 1,
                if (step == steps) " (settled)" else "",
            });
            var parts = try crest.build(crest.Part, alloc, .{
                .width = case.w,
                .height = case.h,
                .version = version,
                .info = info,
                .model = model,
                .thinking = thinking,
                .t = t,
                .ink = if (case.light) light_ink else .{},
            });
            defer parts.deinit(alloc);
            try writeAnsi(&text.writer, parts.items, case.w, if (case.light) light_bg else null);
            try text.writer.writeAll("\x1b[0m\n");
        }
        try out_dir.writeFile(init.io, .{ .sub_path = name, .data = text.written() });
        std.debug.print("{s}/{s}\n", .{ out_dir_path, name });
    }
}

/// The parts as text with SGR escapes: 24-bit colours, bold and dim. With a
/// `ground`, every row is painted to `width` columns on it.
fn writeAnsi(w: *std.Io.Writer, parts: []const crest.Part, width: usize, ground: ?u24) !void {
    var col: usize = 0;
    for (parts) |part| {
        if (std.mem.eql(u8, part.text, "\n")) {
            try fillRow(w, col, width, ground);
            try w.writeAll("\x1b[0m\n");
            col = 0;
            continue;
        }
        try w.writeAll("\x1b[0m");
        if (ground) |bg| try sgrColor(w, 48, bg);
        switch (part.st.fg) {
            .rgb => |rgb| try sgrColor(w, 38, rgb),
            .idx => |idx| try w.print("\x1b[38;5;{d}m", .{idx}),
            .default => {},
        }
        switch (part.st.bg) {
            .rgb => |rgb| try sgrColor(w, 48, rgb),
            .idx => |idx| try w.print("\x1b[48;5;{d}m", .{idx}),
            .default => {},
        }
        if (part.st.bold) try w.writeAll("\x1b[1m");
        if (part.st.dim) try w.writeAll("\x1b[2m");
        try w.writeAll(part.text);
        col += try std.unicode.utf8CountCodepoints(part.text);
    }
    try fillRow(w, col, width, ground);
}

fn fillRow(w: *std.Io.Writer, col: usize, width: usize, ground: ?u24) !void {
    const bg = ground orelse return;
    try w.writeAll("\x1b[0m");
    try sgrColor(w, 48, bg);
    var c = col;
    while (c < width) : (c += 1) try w.writeByte(' ');
}

fn sgrColor(w: *std.Io.Writer, which: u8, rgb: u24) !void {
    try w.print("\x1b[{d};2;{d};{d};{d}m", .{ which, (rgb >> 16) & 0xff, (rgb >> 8) & 0xff, rgb & 0xff });
}
