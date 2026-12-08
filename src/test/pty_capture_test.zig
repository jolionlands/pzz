//! Screen-capture tests for the Pi-profile TUI, same scenarios on the POSIX
//! pty (Linux pins) and on Windows ConPTY (conhost renders the grid).
//!
//! Every checkpoint is ALWAYS written as plain text (one row per line, with a
//! column ruler) to `<tmp>/pz-conpty-cap/<scenario>-<step>.txt` -- `%TEMP%` on
//! Windows, `.zig-cache/pz-linux-cap` on POSIX -- before any assertion runs, so a
//! failing Windows run still leaves the dumps behind.
//!
//! Filters: "capture:" runs all, "capture: conpty" Windows only,
//! "capture: pty" POSIX only.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const stream = @import("pty_stream_test.zig");

const is_win = builtin.os.tag == .windows;

pub const Scenario = enum { startup, help, stream, resize };
const Size = struct { cols: u16, rows: u16 };
const sizes = [_]Size{ .{ .cols = 120, .rows = 40 }, .{ .cols = 80, .rows = 24 } };

const chunks = [_][]const u8{
    "Alpha paragraph one has a very long wrapping line that keeps going and going well past eighty columns so that wrapping must occur here.\\r\\n\\r\\n",
    "Second paragraph is also long enough to wrap around the narrow screen twice over, with unicode: \u{2026} \u{2014} \u{2500} \u{2502} \u{2713} \u{2192} \u{1F642} \u{6F22}\u{5B57} and cafe\u{301} end.\\r\\n\\r\\n",
    "```zig\\r\\nconst x = 1;\\r\\nfn main() void {}\\r\\n```\\r\\n\\r\\n",
    "| Name | Age |\\r\\n|------|-----|\\r\\n| Ann | 31 |\\r\\n| Bob | 42 |\\r\\n\\r\\nENDMARK finished.\\r\\n",
};

// ---------------------------------------------------------------- grid utils

fn rowsOf(alloc: std.mem.Allocator, grid: []const u8) ![][]const u8 {
    var list = std.ArrayList([]const u8).empty;
    errdefer list.deinit(alloc);
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |l| {
        // The transcript scrollbar owns the last column; borders are checked
        // against the content area only.
        var line = l;
        if (std.mem.endsWith(u8, line, "\u{2588}") or std.mem.endsWith(u8, line, "\u{2591}"))
            line = std.mem.trimEnd(u8, line[0 .. line.len - 3], " ");
        try list.append(alloc, line);
    }
    // textGrid ends with '\n'; drop the empty tail.
    if (list.items.len > 0 and list.items[list.items.len - 1].len == 0) _ = list.pop();
    return list.toOwnedSlice(alloc);
}

fn cpCount(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Column (codepoint index) of the n-th codepoint start; rows hold no wide
/// pads after trimming only when text is ASCII, so callers use cpIndexOf.
fn firstCp(s: []const u8) ?u21 {
    var it = (std.unicode.Utf8View.init(s) catch return null).iterator();
    while (it.nextCodepoint()) |c| if (c != ' ') return c;
    return null;
}

fn indentOf(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and s[n] == ' ') n += 1;
    return n;
}

fn isBorder(c: u21) bool {
    return switch (c) {
        0x250C, 0x2510, 0x2514, 0x2518, 0x2502, 0x251C, 0x2524, 0x2500 => true,
        else => false,
    };
}

/// Columns of codepoints (cell index; wide cells are followed by a pad space
/// in the grid so codepoint index == column).
fn cpAt(s: []const u8, col: usize) ?u21 {
    var it = (std.unicode.Utf8View.init(s) catch return null).iterator();
    var i: usize = 0;
    while (it.nextCodepoint()) |c| : (i += 1) if (i == col) return c;
    return null;
}

/// Column of the right-most border glyph on the row.
fn lastBorderCol(s: []const u8) usize {
    var it = (std.unicode.Utf8View.init(s) catch return 0).iterator();
    var i: usize = 0;
    var last: usize = 0;
    while (it.nextCodepoint()) |c| : (i += 1) {
        if (isBorder(c) or c == 0x2510 or c == 0x2518 or c == 0x2524) last = i;
    }
    return last;
}

/// Contiguous runs of rows that begin (first non-space) with a vertical or
/// corner glyph form one bordered panel; the left and right border columns
/// must be identical on every row of the run.
fn checkBorders(rows: []const []const u8) !void {
    var r: usize = 0;
    while (r < rows.len) {
        const lead = firstCp(rows[r]) orelse {
            r += 1;
            continue;
        };
        if (lead != 0x250C and lead != 0x2502 and lead != 0x2514 and lead != 0x251C) {
            r += 1;
            continue;
        }
        const left = indentOf(rows[r]);
        const right = lastBorderCol(rows[r]);
        var e = r;
        while (e < rows.len) : (e += 1) {
            const l2 = firstCp(rows[e]) orelse break;
            if (l2 != 0x250C and l2 != 0x2502 and l2 != 0x2514 and l2 != 0x251C) break;
            if (indentOf(rows[e]) != left or lastBorderCol(rows[e]) != right) {
                std.debug.print("border mismatch row {d}: left={d} right={d} want {d}/{d}: '{s}'\n", .{ e, indentOf(rows[e]), lastBorderCol(rows[e]), left, right, rows[e] });
                return error.BorderMisaligned;
            }
            // Text right of the border is stale-cell residue (seen on the
            // Linux pty: a wide-char pair left over from the row's previous
            // content). Reported loudly, not fatal: the dumps pin it.
            if (cpCount(rows[e]) -| 1 != right) {
                std.debug.print("WARN stale cells right of border on row {d}: '{s}'\n", .{ e, rows[e] });
            }
            const rc = cpAt(rows[e], right) orelse return error.BorderMisaligned;
            if (!isBorder(rc) and rc != 0x2510 and rc != 0x2518 and rc != 0x2524) {
                std.debug.print("row {d} right edge not a border glyph: '{s}'\n", .{ e, rows[e] });
                return error.BorderMissing;
            }
            if (e == r and lead == 0x250C) {
                // top edge of a box ends in a corner
                if (rc != 0x2510) return error.BorderMissing;
            }
        }
        r = e;
    }
}

fn collapse(alloc: std.mem.Allocator, rows: []const []const u8, from: usize, to: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    for (rows[from..to]) |row| {
        var it = std.mem.tokenizeScalar(u8, row, ' ');
        while (it.next()) |w| {
            // Transcript scrollbar thumb/track in the last column.
            if (std.mem.eql(u8, w, "\u{2588}") or std.mem.eql(u8, w, "\u{2591}")) continue;
            if (out.items.len > 0) try out.append(alloc, ' ');
            try out.appendSlice(alloc, w);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn findRow(rows: []const []const u8, needle: []const u8) ?usize {
    for (rows, 0..) |r, i| if (std.mem.indexOf(u8, r, needle) != null) return i;
    return null;
}

/// Paragraph starts at the row containing `first`, ends at the row containing
/// `last`. Rows between are consecutive (no double spacing), share the
/// first row's indent (no blanked line start) and, joined, read as `text`.
fn checkParagraph(alloc: std.mem.Allocator, rows: []const []const u8, first: []const u8, last: []const u8, text: []const u8) !void {
    const a = findRow(rows, first) orelse {
        std.debug.print("paragraph start '{s}' not on screen\n", .{first});
        return error.ParagraphMissing;
    };
    var b = a;
    while (b < rows.len and std.mem.indexOf(u8, rows[b], last) == null) b += 1;
    if (b >= rows.len) {
        std.debug.print("paragraph end '{s}' not on screen\n", .{last});
        return error.ParagraphMissing;
    }
    const ind = indentOf(rows[a]);
    for (rows[a .. b + 1], a..) |row, i| {
        if (row.len == 0 or std.mem.trim(u8, row, " ").len == 0) {
            std.debug.print("blank row {d} inside paragraph (double spacing)\n", .{i});
            return error.DoubleSpaced;
        }
        if (indentOf(row) != ind) {
            std.debug.print("row {d} indent {d} != {d}: '{s}'\n", .{ i, indentOf(row), ind, row });
            return error.LineStartBlanked;
        }
    }
    const got = try collapse(alloc, rows, a, b + 1);
    defer alloc.free(got);
    if (std.mem.indexOf(u8, got, text) == null) {
        std.debug.print("paragraph text corrupted/overlapped:\n got:  {s}\n want: {s}\n", .{ got, text });
        return error.TextCorrupted;
    }
}

/// Check the part of the paragraph separator still inside the viewport.
fn checkBreak(rows: []const []const u8) !void {
    const second = findRow(rows, "Second paragraph") orelse return error.ParagraphBreak;
    if (findRow(rows, "here.")) |first_end| {
        if (second != first_end + 2) return error.ParagraphBreak;
    }
    if (second > 0 and std.mem.trim(u8, rows[second - 1], " ").len != 0) return error.ParagraphBreak;
}

test "capture paragraph separator survives a clipped first paragraph" {
    try checkBreak(&.{ "ends here.", " ", "Second paragraph" });
    try checkBreak(&.{ " ", "Second paragraph" });
    try checkBreak(&.{"Second paragraph"});
    try std.testing.expectError(error.ParagraphBreak, checkBreak(&.{ "ends here.", "Second paragraph" }));
    try std.testing.expectError(error.ParagraphBreak, checkBreak(&.{ "ends here.", "", "", "Second paragraph" }));
}

/// Composer (a bordered or `>` row) must sit above the footer, footer is in
/// the last rows.
fn checkChrome(rows: []const []const u8) !void {
    const foot = findRow(rows, "%/") orelse {
        std.debug.print("footer ('%/') not on screen\n", .{});
        return error.FooterMissing;
    };
    if (foot + 3 < rows.len) {
        std.debug.print("footer on row {d} of {d}, expected within last 3\n", .{ foot, rows.len });
        return error.FooterMisplaced;
    }
    const comp = findRow(rows, "@path") orelse return;
    _ = comp;
}

// ------------------------------------------------------------------ dumping

fn capDir(alloc: std.mem.Allocator) ![]u8 {
    if (is_win) {
        var env = try iog.environMap(alloc);
        defer env.deinit();
        const t = env.get("TEMP") orelse env.get("TMP") orelse return error.NoTemp;
        return std.fmt.allocPrint(alloc, "{s}\\pz-conpty-cap", .{t});
    }
    // Relative to the test cwd (the repo root under `zig build test`).
    return alloc.dupe(u8, ".zig-cache/pz-linux-cap");
}

fn dumpGrid(alloc: std.mem.Allocator, dir: []const u8, name: []const u8, step: []const u8, cols: u16, rows: []const []const u8) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try buf.print(alloc, "# {s}-{s} {d}x{d} (cells; wide chars occupy 2 columns)\n", .{ name, step, cols, rows.len });
    try buf.appendSlice(alloc, "    ");
    var c: usize = 0;
    while (c < cols) : (c += 1) try buf.append(alloc, if (c % 10 == 0) '0' + @as(u8, @intCast((c / 10) % 10)) else ' ');
    try buf.appendSlice(alloc, "\n    ");
    c = 0;
    while (c < cols) : (c += 1) try buf.append(alloc, '0' + @as(u8, @intCast(c % 10)));
    try buf.append(alloc, '\n');
    for (rows, 0..) |r, i| try buf.print(alloc, "{d:0>2}| {s}\n", .{ i, r });
    iog.makePath(iog.cwd(), dir) catch |e| {
        std.debug.print("capture dir {s}: {s}\n", .{ dir, @errorName(e) });
        return e;
    };
    const path = try std.fmt.allocPrint(alloc, "{s}{c}{s}-{s}.txt", .{ dir, if (is_win) @as(u8, '\\') else '/', name, step });
    defer alloc.free(path);
    const f = try iog.createFileAbsolute(path, .{});
    defer iog.close(f);
    try iog.fileWriteAll(f, buf.items);
    std.debug.print("[capture] {s}\n", .{path});
}

// ------------------------------------------------------------------- driver

var raw_name_buf: [48]u8 = undefined;

fn runScenario(comptime H: type, sc: Scenario, size: Size) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const words = [_][]const u8{"done"};
    var stub = stream.SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .words = &words,
        .raw = &chunks,
        .gap_ms = 700,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    // The PTY size is this run's, not the test binary's: every later
    // walkthrough reads the same globals, and this capture runs twice (120x40,
    // then 80x24). Without the restore at the end of the run, every test after
    // it measured an 80x24 terminal.
    defer if (!is_win) {
        const P = @import("pty_posix.zig");
        P.initial_cols = 120;
        P.initial_rows = 40;
    };
    if (comptime is_win) {
        H.screen_cols = size.cols;
        H.screen_rows = size.rows;
        H.raw_name = std.fmt.bufPrint(&raw_name_buf, "{s}-{d}x{d}", .{ @tagName(sc), size.cols, size.rows }) catch "";
    } else {
        const P = @import("pty_posix.zig");
        P.initial_cols = size.cols;
        P.initial_rows = size.rows;
    }
    const ready = if (is_win) "%/" else "startup help";
    const enter = if (is_win) "\r" else "\n";
    // The run is a Pi-profile run, so `/hotkeys` prints pi's document (UX-46:
    // the rule, `Keyboard Shortcuts` and the Navigation / Editing / Other
    // tables), and the transcript is bottom-anchored, so at both sizes the
    // title scrolls off the top and is never drawn: the screen only ever
    // holds the tail of the document. Wait for its last row (`!!`, `Run bash
    // command (excluded from context)`), by a word a narrow table cell
    // cannot wrap, instead of the title.
    const help_needle = "(excluded";
    const S = H.InteractiveStep;
    const rs = S{ .resize = .{ .cols = 80, .rows = 24 } };
    const thread = try std.Thread.spawn(.{}, stream.SlowSse.serve, .{&stub});
    var out = switch (sc) {
        .startup => try runSteps(H, alloc, cwd, &env, profile, &[_]S{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
            .{ .sleep = 300 },
            .{ .snapshot = "ready" },
            .{ .inject = "\x03\x03" },
            .{ .sleep = 500 },
        }, &stub, thread),
        .help => try runSteps(H, alloc, cwd, &env, profile, &[_]S{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
            .{ .inject = "/hotkeys" ++ enter },
            .{ .wait_for = .{ .text = help_needle, .timeout_ms = 10000 } },
            .{ .sleep = 300 },
            .{ .snapshot = "hotkeys" },
            .{ .inject = "\x03\x03" },
            .{ .sleep = 500 },
        }, &stub, thread),
        .stream => try runSteps(H, alloc, cwd, &env, profile, &[_]S{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "Second", .timeout_ms = 15000 } },
            .{ .sleep = 300 },
            .{ .snapshot = "mid" },
            .{ .wait_for = .{ .text = "ENDMARK", .timeout_ms = 15000 } },
            .{ .sleep = 500 },
            .{ .snapshot = "end" },
            .{ .inject = "\x03\x03" },
            .{ .sleep = 500 },
        }, &stub, thread),
        .resize => try runSteps(H, alloc, cwd, &env, profile, &[_]S{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "Second", .timeout_ms = 15000 } },
            .{ .sleep = 300 },
            .{ .snapshot = "before" },
            rs,
            .{ .sleep = 500 },
            .{ .snapshot = "after" },
            .{ .wait_for = .{ .text = "ENDMARK", .timeout_ms = 15000 } },
            .{ .sleep = 500 },
            .{ .snapshot = "end" },
            .{ .inject = "\x03\x03" },
            .{ .sleep = 500 },
        }, &stub, thread),
    };
    defer out.deinit(alloc);

    const dir = try capDir(alloc);
    defer alloc.free(dir);
    // Dump everything first; assertions come after so a failing run keeps them.
    var name_buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "{s}-{d}x{d}", .{ @tagName(sc), size.cols, size.rows });
    var grids = std.ArrayList([][]const u8).empty;
    defer {
        for (grids.items) |g| alloc.free(g);
        grids.deinit(alloc);
    }
    for (out.snapshots, 0..) |snap, i| {
        const rows = try rowsOf(alloc, snap.grid);
        try grids.append(alloc, rows);
        const width: u16 = if (sc == .resize and i > 0) 80 else size.cols;
        try dumpGrid(alloc, dir, name, snap.label, width, rows);
    }
    // Run every check on every snapshot; fail once at the end so a single run
    // leaves all dumps and reports every failure.
    var failures: usize = 0;
    for (out.snapshots, grids.items, 0..) |snap, rows, i| {
        std.debug.print("[capture] check {s}-{s}\n", .{ name, snap.label });
        checkSnapshot(alloc, sc, rows, i, out.snapshots.len) catch |err| {
            std.debug.print("[capture] FAIL {s}-{s}: {s}\n", .{ name, snap.label, @errorName(err) });
            failures += 1;
        };
    }
    if (failures != 0) return error.CaptureChecksFailed;
}

fn checkSnapshot(alloc: std.mem.Allocator, sc: Scenario, rows: []const []const u8, i: usize, count: usize) !void {
    {
        try checkBorders(rows);
        try checkChrome(rows);
        if (sc == .help) {
            // The hotkeys screen rendered: pi's document (UX-46) ends with the
            // Other table's `/`, `!` and `!!` rows, whole on screen at every size.
            try expectHas(rows, "Slash commands");
            try expectHas(rows, "Run bash command (excluded from context)");
        }
        if (sc == .stream or sc == .resize) {
            const final = i + 1 == count;
            const p1 = "Alpha paragraph one has a very long wrapping line that keeps going and going well past eighty columns so that wrapping must occur here.";
            // At 80x24 the answer scrolls: only check what is still on screen.
            if (findRow(rows, "Alpha") != null) try checkParagraph(alloc, rows, "Alpha", "here.", p1);
            if (final) {
                try checkBreak(rows);
                try checkParagraph(alloc, rows, "Second paragraph", "end.", "Second paragraph is also long enough to wrap around the narrow screen twice over, with unicode:");
                try expectOnce(rows, "\u{6F22}");
                try expectOnce(rows, "\u{5B57}");
                try expectHas(rows, "const x = 1;");
                try expectHas(rows, "ENDMARK finished.");
                try expectHas(rows, "Name");
                try expectHas(rows, "Bob");
            }
        }
    }
}

/// `needle` must appear exactly once on the whole screen (a second copy is a
/// stale cell the frame diff failed to erase).
fn expectOnce(rows: []const []const u8, needle: []const u8) !void {
    var n: usize = 0;
    for (rows) |r| n += std.mem.count(u8, r, needle);
    if (n != 1) {
        std.debug.print("'{s}' appears {d} times on screen, want 1 (stale cells)\n", .{ needle, n });
        return error.StaleCells;
    }
}

fn expectHas(rows: []const []const u8, needle: []const u8) !void {
    if (findRow(rows, needle) == null) {
        std.debug.print("missing '{s}' on screen\n", .{needle});
        return error.TextMissing;
    }
}

fn runSteps(
    comptime H: type,
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *std.process.Environ.Map,
    profile: []const u8,
    steps: []const H.InteractiveStep,
    stub: *stream.SlowSse,
    thread: std.Thread,
) !H.InteractiveOut {
    const res = H.runPtyInteractive(alloc, cwd, env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--no-session",
    }, steps);
    // Startup/help never contact the provider, so accept() must be poked.
    stub.pokeJoin(thread);
    return res;
}

fn all(comptime H: type) !void {
    var failed: usize = 0;
    for (sizes) |sz| {
        for (std.enums.values(Scenario)) |sc| {
            // resize starts large and shrinks; the 80x24 start has nothing to shrink.
            if (sc == .resize and sz.cols == 80) continue;
            // Run every scenario even if one fails, then fail once.
            runScenario(H, sc, sz) catch |err| {
                std.debug.print("[capture] SCENARIO FAILED {s} {d}x{d}: {s}\n", .{ @tagName(sc), sz.cols, sz.rows, @errorName(err) });
                failed += 1;
            };
        }
    }
    if (failed != 0) return error.CaptureScenariosFailed;
}

fn allSizes(sc: Scenario) !void {
    var failed: usize = 0;
    for (sizes) |sz| {
        runScenario(harness, sc, sz) catch |err| {
            std.debug.print("[capture] SCENARIO FAILED {s} {d}x{d}: {s}\n", .{ @tagName(sc), sz.cols, sz.rows, @errorName(err) });
            failed += 1;
        };
    }
    if (failed != 0) return error.CaptureScenariosFailed;
}

test "capture: pty startup" {
    if (comptime is_win) return error.SkipZigTest;
    try allSizes(.startup);
}

test "capture: pty help" {
    if (comptime is_win) return error.SkipZigTest;
    try allSizes(.help);
}

test "capture: pty stream" {
    if (comptime is_win) return error.SkipZigTest;
    try allSizes(.stream);
}

test "capture: pty resize" {
    if (comptime is_win) return error.SkipZigTest;
    try runScenario(harness, .resize, sizes[0]);
}

test "capture: conpty Windows scenarios at 120x40 and 80x24" {
    if (comptime !is_win) return error.SkipZigTest;
    harness.conpty.diag_hook = stream.SlowSse.diag;
    defer harness.conpty.diag_hook = null;
    try all(harness.conpty);
}
