//! Slice C increments 3 and 4, unit level: the pure helpers behind `find` and `grep` against the installed
//! Pi/Node (`tools/slice_c_oracle/unit_vectors.mjs`), the argument builders, the executable locator, the
//! command-line length rule, and allocation-failure behaviour of the result formatting.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const pi_search = @import("pi_search.zig");
const pi_find = @import("pi_find.zig");
const pi_grep = @import("pi_grep.zig");
const pi_proc = @import("pi_proc.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const vectors_json = @embedFile("pi_search_unit_vectors.json");

fn b64(alloc: Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer alloc.free(out);
    try decoder.decode(out, text);
    return out;
}

fn field(obj: Value, key: []const u8) Value {
    return obj.object.get(key).?;
}

fn windowsFlavor(item: Value) bool {
    return std.mem.eql(u8, field(item, "flavor").string, "win32");
}

test "CC2b path.relative, path.basename and relativizeFindResultPath equal node:path on every vector" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, a, vectors_json, .{});
    for (field(root, "relative").array.items) |v| {
        const from = try b64(a, field(v, "from").string);
        const to = try b64(a, field(v, "to").string);
        const want = try b64(a, field(v, "expect").string);
        const got = try pi_search.nodeRelative(std.testing.allocator, from, to, windowsFlavor(v));
        defer std.testing.allocator.free(got);
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("relative({s}, {s}): node {s}, pz {s}\n", .{ from, to, want, got });
            return error.TestExpectedEqual;
        }
    }
    for (field(root, "basenames").array.items) |v| {
        const path = try b64(a, field(v, "path").string);
        const want = try b64(a, field(v, "expect").string);
        try std.testing.expectEqualStrings(want, pi_search.nodeBasename(path, windowsFlavor(v)));
    }
    for (field(root, "relativize").array.items) |v| {
        const result = try b64(a, field(v, "result").string);
        const search = try b64(a, field(v, "search").string);
        const want = try b64(a, field(v, "expect").string);
        const got = try pi_find.relativize(std.testing.allocator, result, search, windowsFlavor(v));
        defer std.testing.allocator.free(got);
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("relativize({s}, {s}): Pi {s}, pz {s}\n", .{ result, search, want, got });
            return error.TestExpectedEqual;
        }
    }
}

test "CC2b truncateLine equals Pi on every vector (UTF-16 units, split surrogate pairs)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, a, vectors_json, .{});
    var truncated: usize = 0;
    for (field(root, "truncate").array.items) |v| {
        const line = try b64(a, field(v, "line").string);
        const want = try b64(a, field(v, "text").string);
        const got = try pi_search.truncateLine(std.testing.allocator, line);
        defer std.testing.allocator.free(got.text);
        try std.testing.expectEqualStrings(want, got.text);
        try std.testing.expectEqual(field(v, "wasTruncated").bool, got.truncated);
        if (got.truncated) truncated += 1;
    }
    try std.testing.expect(truncated >= 6);
}

test "CC2b readline splitting equals Node's on every vector" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, a, vectors_json, .{});
    for (field(root, "readline").array.items) |v| {
        const text = try b64(a, field(v, "text").string);
        var it: pi_search.Lines = .{ .text = text };
        var index: usize = 0;
        const want = field(v, "lines").array.items;
        while (it.next()) |line| : (index += 1) {
            try std.testing.expect(index < want.len);
            try std.testing.expectEqualStrings(try b64(a, want[index].string), line);
        }
        try std.testing.expectEqual(want.len, index);
    }
}

test "CC1e find argv builder: pattern rewrite, limits, git marker" {
    const alloc = std.testing.allocator;
    const Case = struct { pattern: []const u8, windows: bool, inside: bool, limit: f64, want: []const []const u8 };
    const cases = [_]Case{
        .{ .pattern = "*.ts", .windows = true, .inside = false, .limit = 1000, .want = &.{ "--glob", "--color=never", "--hidden", "--no-require-git", "--max-results", "1000", "--", "*.ts", "S" } },
        .{ .pattern = "src/**/*.spec.ts", .windows = true, .inside = true, .limit = 2.5, .want = &.{ "--glob", "--color=never", "--hidden", "--max-results", "2.5", "--full-path", "--", "**[/\\\\]src[/\\\\]**[/\\\\]*.spec.ts", "S" } },
        .{ .pattern = "src/*.ts", .windows = false, .inside = true, .limit = -1, .want = &.{ "--glob", "--color=never", "--hidden", "--max-results", "-1", "--full-path", "--", "**/src/*.ts", "S" } },
        .{ .pattern = "/abs/*.ts", .windows = false, .inside = true, .limit = 1e21, .want = &.{ "--glob", "--color=never", "--hidden", "--max-results", "1e+21", "--full-path", "--", "/abs/*.ts", "S" } },
        .{ .pattern = "**/x", .windows = false, .inside = true, .limit = 5, .want = &.{ "--glob", "--color=never", "--hidden", "--max-results", "5", "--full-path", "--", "**/x", "S" } },
    };
    for (cases) |c| {
        const argv = try pi_find.buildArgs(alloc, c.pattern, "S", c.limit, c.inside, c.windows);
        defer argv.deinit(alloc);
        try std.testing.expectEqual(c.want.len, argv.items.len);
        for (c.want, argv.items) |w, g| try std.testing.expectEqualStrings(w, g);
    }
}

test "CC1e grep argv builder: flags in Pi's order, an empty glob adds nothing" {
    // Pi 1.4.0 grep.js:93-95 prepends `--no-config`:
    // `const args = ["--no-config", "--json", "--line-number", "--color=never", "--hidden"]`.
    const alloc = std.testing.allocator;
    const full = try pi_grep.buildArgs(alloc, .{ .pattern = "p", .glob = "*.ts", .ignore_case = true, .literal = true }, "S");
    defer full.deinit(alloc);
    const want = [_][]const u8{ "--no-config", "--json", "--line-number", "--color=never", "--hidden", "--ignore-case", "--fixed-strings", "--glob", "*.ts", "--", "p", "S" };
    try std.testing.expectEqual(want.len, full.items.len);
    for (want, full.items) |w, g| try std.testing.expectEqualStrings(w, g);
    const bare = try pi_grep.buildArgs(alloc, .{ .pattern = "p", .glob = "" }, "S");
    defer bare.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 8), bare.items.len);
    // --no-config is first, so an ambient RIPGREP_CONFIG_PATH cannot precede the tool's own flags.
    try std.testing.expectEqualStrings("--no-config", bare.items[0]);
}

test "CC3c Windows command line length follows libuv's quoting" {
    // No quoting: the units of file and arguments plus one space each.
    try std.testing.expectEqual(@as(usize, 1 + (1 + 1) + (1 + 3)), pi_find.windowsCommandLineUnits("f", &.{ "a", "bcd" }));
    // A space forces quotes (+2); an embedded quote is escaped and the pair of quotes added.
    try std.testing.expectEqual(@as(usize, 1 + 1 + 5), pi_find.windowsCommandLineUnits("f", &.{"a b"}));
    try std.testing.expectEqual(@as(usize, 1 + 1 + (2 + 1 + 2 + 1)), pi_find.windowsCommandLineUnits("f", &.{"a\"b"}));
    try std.testing.expectEqual(@as(usize, 1 + 1 + 2), pi_find.windowsCommandLineUnits("f", &.{""}));
    // 40,000 characters are over the limit, 30,000 are not.
    const big = try std.testing.allocator.alloc(u8, 40000);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try std.testing.expect(pi_find.windowsCommandLineUnits("rg", &.{big}) + 1 > pi_find.max_command_units);
    try std.testing.expect(pi_find.windowsCommandLineUnits("rg", &.{big[0..30000]}) + 1 <= pi_find.max_command_units);
}

test "CC2e locator: bin dir first, then absolute PATH entries; never the cwd or a relative entry" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "bin");
    try tmp.dir.createDirPath(iog.get(), "onpath");
    try tmp.dir.createDirPath(iog.get(), "rel");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bin/rg.exe", .data = "" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "onpath/fdfind.exe", .data = "" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "onpath/rg.exe", .data = "" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "rel/fd.exe", .data = "" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const bin = try std.fmt.allocPrint(alloc, "{s}\\bin", .{root});
    defer alloc.free(bin);
    const onpath = try std.fmt.allocPrint(alloc, "{s}\\onpath", .{root});
    defer alloc.free(onpath);
    // A relative entry (`rel`) holds a decoy fd.exe: it must never be found.
    const path_env = try std.fmt.allocPrint(alloc, "rel;{s}", .{onpath});
    defer alloc.free(path_env);
    // rg: the managed bin dir wins over the PATH copy.
    const rg = (try pi_proc.locate(alloc, bin, path_env, .rg)).?;
    defer alloc.free(rg);
    try std.testing.expect(std.mem.startsWith(u8, rg, bin));
    // rg without a bin dir: the PATH copy.
    const rg_path = (try pi_proc.locate(alloc, null, path_env, .rg)).?;
    defer alloc.free(rg_path);
    try std.testing.expect(std.mem.startsWith(u8, rg_path, onpath));
    // fd: only `fdfind` on the absolute entry; the relative decoy is skipped.
    const fd = (try pi_proc.locate(alloc, bin, path_env, .fd)).?;
    defer alloc.free(fd);
    try std.testing.expect(std.mem.endsWith(u8, fd, "fdfind.exe"));
    // Nothing: no bin dir, a PATH of relative entries only.
    try std.testing.expect((try pi_proc.locate(alloc, null, "rel;.;", .fd)) == null);
    try std.testing.expect((try pi_proc.locate(alloc, null, null, .rg)) == null);
}

fn canned(stdout: []const u8, stderr: []const u8, code: ?i32) pi_proc.RunResult {
    return .{ .stdout = @constCast(stdout), .stderr = @constCast(stderr), .code = code };
}

fn findFormatRun(alloc: Allocator) anyerror!void {
    const out = try pi_find.format(alloc, "C:\\p", 3, canned("C:/p/a.ts\nC:/p/d/\n\nC:/p/d/b.ts\r\nC:/p/x.ts\n", "", 0));
    defer out.deinit(alloc);
    try std.testing.expect(out.ok.details_json != null);
}

fn grepFormatRun(alloc: Allocator) anyerror!void {
    const json =
        \\{"type":"begin","data":{"path":{"text":"C:\\p\\a.txt"}}}
        \\{"type":"match","data":{"path":{"text":"C:\\p\\a.txt"},"lines":{"text":"needle here\n"},"line_number":1}}
        \\{"type":"match","data":{"path":{"text":"C:\\p\\a.txt"},"lines":{"text":"needle again\n"},"line_number":2}}
        \\not json
        \\{"type":"match","data":{"path":{"text":"C:\\p\\a.txt"},"lines":{"text":"needle third\n"},"line_number":3}}
        \\
    ;
    const out = try pi_grep.format(alloc, "C:\\p", true, 0, 2, canned(json, "", 0));
    defer out.deinit(alloc);
    try std.testing.expect(out.ok.details_json != null);
}

fn sweep(comptime run: fn (Allocator) anyerror!void) !void {
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        if (run(failing.allocator())) |_| {
            if (!failing.has_induced_failure) return;
            return error.FailureSwallowed;
        } else |err| {
            if (err != error.OutOfMemory) return err;
        }
    }
}

test "CC2f find and grep formatting: allocation-failure sweep over a resize-declining backing, then a plain run" {
    try sweep(findFormatRun);
    try findFormatRun(std.testing.allocator);
    try sweep(grepFormatRun);
    try grepFormatRun(std.testing.allocator);
}

test "CC2c find: result text, notices and errors from canned output" {
    const alloc = std.testing.allocator;
    const a = try pi_find.format(alloc, "C:\\p", 3, canned("C:/p/a.ts\nC:/p/d/\n\nC:/p/d/b.ts\r\n", "", 0));
    defer a.deinit(alloc);
    // Windows-only paths: on POSIX the drive paths are relative, so only compare there.
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("a.ts\nd/\nd/b.ts\n\n[3 results limit reached. Use limit=6 for more, or refine pattern]", a.ok.text);
        try std.testing.expectEqualStrings("{\"resultLimitReached\":3}", a.ok.details_json.?);
    }
    const none = try pi_find.format(alloc, "S", 10, canned("", "", 0));
    defer none.deinit(alloc);
    try std.testing.expectEqualStrings("No files found matching pattern", none.ok.text);
    const bad = try pi_find.format(alloc, "S", 10, canned("", "  boom\n", 2));
    defer bad.deinit(alloc);
    try std.testing.expectEqualStrings("boom", bad.failed.text);
    const silent = try pi_find.format(alloc, "S", 10, canned("", "", 5));
    defer silent.deinit(alloc);
    try std.testing.expectEqualStrings("fd exited with code 5", silent.failed.text);
    // Non-zero with output continues as a success.
    const partial = try pi_find.format(alloc, "/p", 10, canned("/p/a\n", "warn", 1));
    defer partial.deinit(alloc);
    try std.testing.expect(partial == .ok);
}

test "CC2c grep: exit-code rule, limit acceptance, bad lines, matchCount before the path check" {
    const alloc = std.testing.allocator;
    const hit = "{\"type\":\"match\",\"data\":{\"path\":{\"text\":\"/p/a\"},\"lines\":{\"text\":\"x\\n\"},\"line_number\":1}}\n";
    // exit 2 with matches and no limit hit: the error.
    const err2 = try pi_grep.format(alloc, "/p", true, 0, 100, canned(hit, "rg: broken\n", 2));
    defer err2.deinit(alloc);
    try std.testing.expectEqualStrings("rg: broken", err2.failed.text);
    // the same exit code is accepted once the limit stopped rg.
    const killed = try pi_grep.format(alloc, "/p", true, 0, 1, canned(hit, "rg: broken\n", null));
    defer killed.deinit(alloc);
    try std.testing.expect(killed == .ok);
    try std.testing.expectEqualStrings("{\"matchLimitReached\":1}", killed.ok.details_json.?);
    // A match without a usable path counts toward the limit but prints nothing.
    const nopath = "{\"type\":\"match\",\"data\":{\"path\":{\"text\":\"\"},\"lines\":{\"text\":\"x\\n\"},\"line_number\":1}}\n";
    const counted = try pi_grep.format(alloc, "/p", true, 0, 1, canned(nopath ++ hit, "", 1));
    defer counted.deinit(alloc);
    try std.testing.expectEqualStrings("\n\n[1 matches limit reached. Use limit=2 for more, or refine pattern]", counted.ok.text);
    const nothing = try pi_grep.format(alloc, "/p", true, 0, 100, canned("not json\n{\"type\":\"summary\"}\n", "", 1));
    defer nothing.deinit(alloc);
    try std.testing.expectEqualStrings("No matches found", nothing.ok.text);
}
