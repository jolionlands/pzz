//! Row P17, part D: the changelog viewer and the frame of the owner's
//! `pi-blackhole` 0.5.3 package, replayed against the package's own
//! `changelog.ts` and `frame.ts` run under Node (`blackhole_changelog_oracle.json`).
const std = @import("std");
const cl = @import("blackhole_changelog.zig");
const box = @import("blackhole_box.zig");
const editor = @import("editor.zig");
const frame_mod = @import("frame.zig");
const overlay = @import("blackhole_overlay.zig");

const oracle_json = @embedFile("blackhole_changelog_oracle.json");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("oracle lacks {s}", .{key});
}

fn intOf(v: Value) i64 {
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => std.debug.panic("not an integer", .{}),
    };
}

test "P17-D changelog: the vendored text is the package's file, byte for byte" {
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, oracle_json, .{});
    defer parsed.deinit();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cl.text, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(get(parsed.value, "changelogSha256").string, &hex);
    try std.testing.expectEqual(@as(usize, 90291), cl.text.len);
}

test "P17-D changelog: the entries, sections and display lines are the package's" {
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, oracle_json, .{});
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The real file.
    const entries = try cl.parseEntries(arena, cl.text);
    const versions = get(parsed.value, "entryVersions").array.items;
    try std.testing.expectEqual(versions.len, entries.len);
    for (versions, entries) |want, got| {
        try std.testing.expectEqualStrings(want.array.items[0].string, got.version);
        if (want.array.items[1] == .null) {
            try std.testing.expect(got.date == null);
        } else {
            try std.testing.expectEqualStrings(want.array.items[1].string, got.date.?);
        }
        try std.testing.expectEqual(intOf(want.array.items[2]), @as(i64, @intCast(got.sections.len)));
    }
    const plain = try cl.plainLines(arena, entries);
    const want_plain = get(parsed.value, "plain").array.items;
    try std.testing.expectEqual(want_plain.len, plain.len);
    for (want_plain, plain) |want, got| try std.testing.expectEqualStrings(want.string, got);

    // Synthetic files: spacing, CRLF, orphans, odd headings.
    for (get(parsed.value, "docs").array.items) |doc| {
        const doc_entries = try cl.parseEntries(arena, get(doc, "text").string);
        const want_plain_lines = get(doc, "plain").array.items;
        const got_plain = try cl.plainLines(arena, doc_entries);
        try std.testing.expectEqual(want_plain_lines.len, got_plain.len);
        for (want_plain_lines, got_plain) |want, got| try std.testing.expectEqualStrings(want.string, got);
        const want_entries = get(doc, "entries").array.items;
        try std.testing.expectEqual(want_entries.len, doc_entries.len);
        for (want_entries, doc_entries) |want, got| {
            try std.testing.expectEqualStrings(get(want, "version").string, got.version);
            const date = want.object.get("date");
            if (date == null) {
                try std.testing.expect(got.date == null);
            } else {
                try std.testing.expectEqualStrings(date.?.string, got.date.?);
            }
            const sections = get(want, "sections").array.items;
            try std.testing.expectEqual(sections.len, got.sections.len);
            for (sections, got.sections) |ws, gs| {
                try std.testing.expectEqualStrings(get(ws, "heading").string, gs.heading);
                const items = get(ws, "items").array.items;
                try std.testing.expectEqual(items.len, gs.items.len);
                for (items, gs.items) |wi, gi| try std.testing.expectEqualStrings(wi.string, gi);
            }
        }
    }
}

test "P17-D changelog: the inline markdown is stripped the way the package strips it" {
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, oracle_json, .{});
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = get(parsed.value, "strip").array.items;
    try std.testing.expect(rows.len > 300);
    for (rows) |row| {
        const got = try cl.stripMarkdownInline(arena_state.allocator(), row.array.items[0].string);
        try std.testing.expectEqualStrings(row.array.items[1].string, got);
    }
}

test "P17-D changelog: the frame's geometry is the package's frame()" {
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, oracle_json, .{});
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const frames = get(parsed.value, "frames").array.items;
    try std.testing.expect(frames.len > 90);
    for (frames) |entry| {
        const body_values = get(entry, "body").array.items;
        const body = try arena.alloc(box.Row, body_values.len);
        for (body_values, 0..) |line, i| body[i] = try box.single(arena, line.string, .text);
        const opts = get(entry, "opts");
        const rows = try box.frame(arena, body, @intCast(intOf(get(entry, "width"))), .{
            .title = if (opts.object.get("title")) |t| t.string else null,
            .subtitle = if (opts.object.get("subtitle")) |s| s.string else null,
            .fixed_inner_rows = if (opts.object.get("fixedInnerRows")) |f| @intCast(intOf(f)) else null,
        });
        const want = get(entry, "lines").array.items;
        try std.testing.expectEqual(want.len, rows.len);
        for (want, rows) |w, row| try std.testing.expectEqualStrings(w.string, try box.rowText(arena, row));
    }

    for (get(parsed.value, "rows").array.items) |row| {
        const r = row.array.items;
        try std.testing.expectEqual(
            @as(usize, @intCast(intOf(r[3]))),
            box.responsiveInnerRows(@intCast(intOf(r[0])), @intCast(intOf(r[1])), @intCast(intOf(r[2]))),
        );
    }
    for (get(parsed.value, "contentWidths").array.items) |row| {
        const r = row.array.items;
        try std.testing.expectEqual(@as(usize, @intCast(intOf(r[1]))), box.frameContentWidth(@intCast(intOf(r[0]))));
    }
}

fn plainOf(arena: Allocator, rows: []const box.Row) ![]const []const u8 {
    const out = try arena.alloc([]const u8, rows.len);
    for (rows, out) |row, *slot| slot.* = try box.rowText(arena, row);
    return out;
}

test "P17-D changelog: the viewer scrolls by a line and by five, and Esc closes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var viewer = try cl.Viewer.init(arena);
    viewer.terminal_rows = 40;

    // The first render: the title, no "earlier" marker, a "more" marker, the hint.
    var rows = try plainOf(arena, try viewer.render(arena, 100));
    try std.testing.expect(std.mem.startsWith(u8, rows[0], "╭── pi-blackhole v0.5.3 — Changelog ──"));
    // inner rows for 40 terminal rows: min(45, floor(40*0.85) - 4) = 30; the frame is 30 + 4.
    try std.testing.expectEqual(@as(usize, 30 + 4), rows.len);
    try std.testing.expect(std.mem.indexOf(u8, rows[2], "## [0.5.3]") != null or std.mem.indexOf(u8, rows[2], "## [") != null);
    var saw_more = false;
    var saw_earlier = false;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row, " more") != null) saw_more = true;
        if (std.mem.indexOf(u8, row, "earlier") != null) saw_earlier = true;
    }
    try std.testing.expect(saw_more);
    try std.testing.expect(!saw_earlier);

    // ↓ scrolls one line, PgDn five, ↑ and PgUp back; the top clamps at zero.
    try std.testing.expect(try viewer.handleKey(arena, .down) == .keep);
    try std.testing.expectEqual(@as(usize, 1), viewer.scroll);
    try std.testing.expect(try viewer.handleKey(arena, .page_down) == .keep);
    try std.testing.expectEqual(@as(usize, 6), viewer.scroll);
    _ = try viewer.handleKey(arena, .up);
    try std.testing.expectEqual(@as(usize, 5), viewer.scroll);
    _ = try viewer.handleKey(arena, .page_up);
    _ = try viewer.handleKey(arena, .page_up);
    try std.testing.expectEqual(@as(usize, 0), viewer.scroll);

    // Scrolled, the "earlier" marker shows and the first body line moves.
    _ = try viewer.handleKey(arena, .page_down);
    rows = try plainOf(arena, try viewer.render(arena, 100));
    var earlier: ?[]const u8 = null;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row, "↑ 5 earlier") != null) earlier = row;
    }
    try std.testing.expect(earlier != null);

    // The bottom clamps: far past the end, the viewer shows the last lines and no "more".
    for (0..400) |_| _ = try viewer.handleKey(arena, .page_down);
    rows = try plainOf(arena, try viewer.render(arena, 100));
    for (rows) |row| try std.testing.expect(std.mem.indexOf(u8, row, " more") == null);

    // Esc and Ctrl+C close; any other key is ignored.
    try std.testing.expect(try viewer.handleKey(arena, .enter) == .keep);
    try std.testing.expect(try viewer.handleKey(arena, .esc) == .close);
    try std.testing.expect(try viewer.handleKey(arena, .ctrl_c) == .close);
}

test "P17-D changelog: the overlay paints the framed viewer in the middle of the screen and closes on Esc" {
    const alloc = std.testing.allocator;
    var frm = try frame_mod.Frame.init(alloc, 100, 40);
    defer frm.deinit(alloc);
    const widget = try overlay.Widget.openChangelog(alloc);
    defer widget.deinit();
    try widget.render(&frm);

    // The box is 92% of the width, centred, and its top border carries the title.
    const width = box.overlayWidth(100);
    try std.testing.expectEqual(@as(usize, 92), width);
    const x0 = (100 - width) / 2;
    var found_row: ?usize = null;
    for (0..frm.h) |y| {
        const c = try frm.cell(x0, y);
        if (c.cp == 0x256D) { // ╭
            found_row = y;
            break;
        }
    }
    try std.testing.expect(found_row != null);
    // Nothing outside the box is drawn: the cell left of its corner is blank.
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(x0 - 1, found_row.?)).cp);
    const right = try frm.cell(x0 + width - 1, found_row.?);
    try std.testing.expectEqual(@as(u21, 0x256E), right.cp); // ╮

    // PgDn scrolls (the viewer re-renders), Esc closes.
    try std.testing.expect((try widget.handleKey(.page_down)) == .keep);
    try std.testing.expect((try widget.handleKey(.esc)) == .close);
}
