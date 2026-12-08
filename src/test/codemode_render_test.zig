//! CM-4: Pi 1.4.0's codemode result assembly, rendering and truncation.
//!
//! Pi to read: `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js`
//! (`DEFAULT_MAX_OUTPUT_TOKENS` :248, `CHARS_PER_TOKEN` :250, `valueText` :252-256,
//! `formatOutput` :263-284, `joinAdjacentText` :290-316, `formatCallSummary` :317-321,
//! `formatError` :322-332, `spillOutput` :334-341, `IMAGE_EXTENSIONS` :343-348, `saveImages`
//! :354-383, `truncateOutput` :389-410, the tail of `executeCodemode` :545-578),
//! `.../pi-coding-agent/dist/core/tools/truncate.js` (`formatSize` :26-35) and
//! `.pi-ref/1.4.0/pi-codemode/dist/runtime/execution.js` (`parseScriptError` :85-96).
//!
//! Expected text: every string compared below is Pi's own output, not a transcription.
//! `node tools/codemode_result_oracle.mjs <pi-ref-dir>` evaluates `execution.js`, `truncate.js`,
//! `source.js` and `execute.js` as one module (imports replaced by literal stand-ins) and writes
//! `codemode_render_140.json` with its `.provenance.json` sibling. The `scripts` section calls the
//! real `executeCodemode` — header, wall time, `==>` prefixes, console block, `Script error:`
//! suffix, truncation, spilled file and image labels included — with only `CodemodeSandbox` (a
//! canned result and a fake clock) and `writeOutputFile` (deterministic paths) standing in, so the
//! whole model-facing text is Pi's. Node was available here (`node --version` = v20.16.0); the Pi
//! files came from `git show integ-1.4:.pi-ref/1.4.0/...` into a scratch directory.
//!
//! The write sink is a test double whose paths match the oracle's: both name output files
//! `/tmp/pi-codemode-<n><extension>`, so `[Image saved to …]` and `[Full output: …]` compare byte
//! for byte.

const std = @import("std");
const testing = std.testing;

const render = @import("../core/codemode/render.zig");
const types = @import("../core/codemode/types.zig");

const fixture_text = @embedFile("codemode_render_140.json");

const FixtureError = error{ NotAString, NotAnInteger, NotAnArray, NotABool, NoCase };

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return switch (value) {
        .object => |object| object.get(name) orelse std.json.Value.null,
        else => std.json.Value.null,
    };
}

fn text(value: std.json.Value, name: []const u8) FixtureError![]const u8 {
    return switch (field(value, name)) {
        .string => |s| s,
        else => error.NotAString,
    };
}

fn integer(value: std.json.Value, name: []const u8) FixtureError!usize {
    return switch (field(value, name)) {
        .integer => |n| @intCast(n),
        else => error.NotAnInteger,
    };
}

fn boolean(value: std.json.Value, name: []const u8) FixtureError!bool {
    return switch (field(value, name)) {
        .bool => |b| b,
        else => error.NotABool,
    };
}

fn array(value: std.json.Value, name: []const u8) FixtureError![]std.json.Value {
    return switch (field(value, name)) {
        .array => |items_value| items_value.items,
        else => error.NotAnArray,
    };
}

fn entryByName(list: []std.json.Value, name: []const u8) FixtureError!std.json.Value {
    for (list) |entry| {
        if (std.mem.eql(u8, try text(entry, "label"), name)) return entry;
    }
    return error.NoCase;
}

/// The fixture's item list under `name` as the spine's items: `{type:"text", text}`,
/// `{type:"text", text, console:true}` and `{type:"image", data, mimeType}` (`vm.js:227-235`).
fn items(a: std.mem.Allocator, value: std.json.Value, name: []const u8) ![]types.Item {
    var out: std.ArrayList(types.Item) = .empty;
    for (try array(value, name)) |item| {
        const kind = try text(item, "type");
        if (std.mem.eql(u8, kind, "text")) {
            if (field(item, "console") == .bool and field(item, "console").bool) {
                try out.append(a, .{ .console = try text(item, "text") });
            } else {
                try out.append(a, .{ .text = try text(item, "text") });
            }
        } else if (std.mem.eql(u8, kind, "image")) {
            try out.append(a, .{ .image = .{
                .data = try text(item, "data"),
                .mime_type = try text(item, "mimeType"),
            } });
        } else return error.NotAString;
    }
    return out.toOwnedSlice(a);
}

/// The fixture's call records, as the spine holds them.
fn calls(a: std.mem.Allocator, value: std.json.Value) ![]types.CallRecord {
    var out: std.ArrayList(types.CallRecord) = .empty;
    const list = switch (field(value, "calls")) {
        .array => |items_value| items_value.items,
        else => &.{},
    };
    for (list) |call| {
        const status = types.CallStatus.fromText(try text(call, "status")) orelse return error.NotAString;
        try out.append(a, .{
            .id = try a.dupe(u8, try text(call, "id")),
            .name = try text(call, "name"),
            .args_preview = try a.dupe(u8, try text(call, "args")),
            .status = status,
            .duration_ms = 3,
        });
    }
    return out.toOwnedSlice(a);
}

/// The failure an entry carries under `error`: `{kind, name?, message, stack?}`.
fn failure(a: std.mem.Allocator, value: std.json.Value) !types.Failure {
    const error_value = field(value, "error");
    const kind_text = try text(error_value, "kind");
    const kind: types.FailureKind = if (std.mem.eql(u8, kind_text, "script"))
        .script
    else if (std.mem.eql(u8, kind_text, "timeout"))
        .timeout
    else if (std.mem.eql(u8, kind_text, "aborted"))
        .aborted
    else
        .sandbox;
    const name = field(error_value, "name");
    const stack = field(error_value, "stack");
    return .{
        .kind = kind,
        .message = try a.dupe(u8, try text(error_value, "message")),
        .name = if (name == .null) null else try a.dupe(u8, try text(error_value, "name")),
        .stack = if (stack == .null) null else try a.dupe(u8, try text(error_value, "stack")),
    };
}

/// The output-file sink Pi's `writeOutputFile` would be: `/tmp/pi-codemode-<n><extension>`, with a
/// failure message when the case says the write fails.
const FakeFiles = struct {
    a: std.mem.Allocator,
    fail: ?[]const u8 = null,
    written: std.ArrayList(Written) = .empty,

    const Written = struct { extension: []const u8, data: []const u8 };

    fn sink(self: *FakeFiles) render.OutputFiles {
        return .{ .ctx = self, .write = write };
    }

    fn write(ctx: ?*anyopaque, a: std.mem.Allocator, extension: []const u8, data: []const u8) std.mem.Allocator.Error!render.Saved {
        const self: *FakeFiles = @ptrCast(@alignCast(ctx.?));
        try self.written.append(self.a, .{
            .extension = try self.a.dupe(u8, extension),
            .data = try self.a.dupe(u8, data),
        });
        if (self.fail) |message| return .{ .failed = message };
        return .{ .path = try std.fmt.allocPrint(a, "/tmp/pi-codemode-{d}{s}", .{ self.written.items.len - 1, extension }) };
    }
};

/// One item list compared with the fixture's: text, console and image items with their payloads.
fn expectItems(expected: []std.json.Value, actual: []const types.Item) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        switch (got) {
            .text => |value| {
                try testing.expectEqualStrings("text", try text(want, "type"));
                try testing.expectEqualStrings(try text(want, "text"), value);
                try testing.expect(!(field(want, "console") == .bool and field(want, "console").bool));
            },
            .console => |value| {
                try testing.expectEqualStrings("text", try text(want, "type"));
                try testing.expect(try boolean(want, "console"));
                try testing.expectEqualStrings(try text(want, "text"), value);
            },
            .image => |value| {
                try testing.expectEqualStrings("image", try text(want, "type"));
                try testing.expectEqualStrings(try text(want, "data"), value.data);
                try testing.expectEqualStrings(try text(want, "mimeType"), value.mime_type);
            },
        }
    }
}

/// One written file compared with the fixture's: the extension, then the bytes (as text for the
/// spilled output, as base64 for an image, whichever the oracle recorded).
fn expectFiles(expected: []std.json.Value, written: []const FakeFiles.Written) !void {
    try testing.expectEqual(expected.len, written.len);
    for (expected, written) |want, got| {
        try testing.expectEqualStrings(try text(want, "extension"), got.extension);
        if (field(want, "text") != .null) try testing.expectEqualStrings(try text(want, "text"), got.data);
        if (field(want, "base64") != .null) {
            const encoded = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(got.data.len));
            defer testing.allocator.free(encoded);
            try testing.expectEqualStrings(try text(want, "base64"), std.base64.standard.Encoder.encode(encoded, got.data));
        }
    }
}

test "CM4 render: the header is Pi's for a completed script" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // Pi's two constants (`execute.js:248-250`).
    try testing.expectEqual(try integer(field(root, "constants"), "defaultMaxOutputTokens"), render.DEFAULT_MAX_OUTPUT_TOKENS);
    try testing.expectEqual(try integer(field(root, "constants"), "charsPerToken"), render.CHARS_PER_TOKEN);

    // `((now - startedAt) / 1000).toFixed(1)`.
    for (try array(root, "wallTimes")) |entry| {
        try testing.expectEqualStrings(try text(entry, "text"), try render.wallSeconds(a, try integer(entry, "ms")));
    }

    // `Script completed\nWall time 1.2 seconds\nOutput:\n` for a completed script, `Script failed`
    // for a failed one.
    {
        var files: FakeFiles = .{ .a = a };
        const rendered = try render.assemble(a, .{
            .ok = true,
            .output = &.{.{ .text = "hello" }},
            .elapsed_ms = 1234,
            .files = files.sink(),
        });
        try testing.expectEqual(@as(usize, 2), rendered.items.len);
        try testing.expectEqualStrings("Script completed\nWall time 1.2 seconds\nOutput:\n", rendered.items[0].text);
        try testing.expectEqualStrings("hello", rendered.items[1].text);
        try testing.expect(rendered.full_output_path == null);
    }
    {
        var files: FakeFiles = .{ .a = a };
        const rendered = try render.assemble(a, .{
            .ok = false,
            .failure = .{ .kind = .script, .message = try a.dupe(u8, "boom") },
            .elapsed_ms = 4321,
            .files = files.sink(),
        });
        try testing.expectEqualStrings("Script failed\nWall time 4.3 seconds\nOutput:\n", rendered.items[0].text);
        try testing.expectEqualStrings("Script error:\nError: boom\n\nNo tool calls were made.", rendered.items[1].text);
    }

    // No output at all is just the header, exactly as Pi sends it.
    {
        var files: FakeFiles = .{ .a = a };
        const rendered = try render.assemble(a, .{ .ok = true, .elapsed_ms = 0, .files = files.sink() });
        try testing.expectEqual(@as(usize, 1), rendered.items.len);
        try testing.expectEqualStrings("Script completed\nWall time 0.0 seconds\nOutput:\n", rendered.items[0].text);
    }
}

test "CM4 render: a single text item has no ==> prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "outputs")) |entry| {
        try expectItems(try array(entry, "items"), try render.formatOutput(a, try items(a, entry, "input")));
    }

    // One text item keeps its own text, and an image is never renamed.
    try testing.expectEqualStrings("a", (try render.formatOutput(a, &.{.{ .text = "a" }}))[0].text);
    try testing.expectEqualStrings("", (try render.formatOutput(a, &.{.{ .text = "" }}))[0].text);
}

test "CM4 render: several text items get ==> text N/M <== " {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    const formatted = try render.formatOutput(a, &.{ .{ .text = "a" }, .{ .text = "b" }, .{ .text = "c" } });
    try testing.expectEqual(@as(usize, 3), formatted.len);
    try testing.expectEqualStrings("==> text 1/3 <==\na", formatted[0].text);
    try testing.expectEqualStrings("==> text 2/3 <==\nb", formatted[1].text);
    try testing.expectEqualStrings("==> text 3/3 <==\nc", formatted[2].text);

    // A console item does not change `total`: two text items are 1/2 and 2/2, and the console block
    // comes last (`formatOutput`, `execute.js:263-284`).
    const mixed = try entryByName(try array(root, "outputs"), "text-console-text");
    try expectItems(try array(mixed, "items"), try render.formatOutput(a, try items(a, mixed, "input")));
    const three = try entryByName(try array(root, "outputs"), "three-texts");
    try expectItems(try array(three, "items"), try render.formatOutput(a, try items(a, three, "input")));
}

test "CM4 render: console lines come last in one console_output block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // `console.log("a", "b")` + `text("x")`: the console lines are collected and appended as one
    // trailing item, whatever their position in the script's output.
    const formatted = try render.formatOutput(a, &.{ .{ .console = "a b" }, .{ .text = "x" } });
    try testing.expectEqual(@as(usize, 2), formatted.len);
    try testing.expectEqualStrings("x", formatted[0].text);
    try testing.expectEqualStrings("<console_output>\na b\n</console_output>", formatted[1].text);

    // Each console item is one line, in the order the script logged them.
    const two_lines = try render.formatOutput(a, &.{ .{ .console = "a" }, .{ .console = "b" } });
    try testing.expectEqual(@as(usize, 1), two_lines.len);
    try testing.expectEqualStrings("<console_output>\na\nb\n</console_output>", two_lines[0].text);

    for (try array(root, "outputs")) |entry| {
        try expectItems(try array(entry, "items"), try render.formatOutput(a, try items(a, entry, "input")));
    }
}

test "CM4 render: adjacent text is joined with a single newline, images break the join" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "joins")) |entry| {
        try expectItems(try array(entry, "joined"), try render.joinAdjacentText(a, try items(a, entry, "input")));
    }

    const two = try render.joinAdjacentText(a, &.{ .{ .text = "a" }, .{ .text = "b" } });
    try testing.expectEqual(@as(usize, 1), two.len);
    try testing.expectEqualStrings("a\nb", two[0].text);
    const with_image = try render.joinAdjacentText(a, &.{
        .{ .text = "a" },
        .{ .image = .{ .data = "AA==", .mime_type = "image/png" } },
        .{ .text = "b" },
    });
    try testing.expectEqual(@as(usize, 3), with_image.len);
    // A text that already ends in a newline is not given another one.
    const newline = try render.joinAdjacentText(a, &.{ .{ .text = "a\n" }, .{ .text = "b" } });
    try testing.expectEqualStrings("a\nb", newline[0].text);
}

test "CM4 render: a failed script keeps its output and appends Script error:" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // Pi appends the error item after `formatOutput`, so it is joined to the last text item instead
    // of getting a `==>` prefix of its own (`execute.js:551-553`).
    const failed = try entryByName(try array(root, "scripts"), "failed-with-output");
    var files: FakeFiles = .{ .a = a };
    const rendered = try render.assemble(a, .{
        .ok = false,
        .failure = try failure(a, field(failed, "result")),
        .output = try items(a, field(failed, "result"), "output"),
        .calls = try calls(a, field(failed, "result")),
        .elapsed_ms = try integer(failed, "wallMs"),
        .files = files.sink(),
    });
    try testing.expectEqual(@as(usize, 2), rendered.items.len);
    try testing.expectEqualStrings(
        "partial\nScript error:\nError: boom\n    at script:1:7\n\nNo tool calls were made.",
        rendered.items[1].text,
    );
    try testing.expect(try boolean(failed, "isError"));

    // Mentioning the calls that ran: they are not undone (`formatCallSummary`).
    try testing.expectEqualStrings(
        "Tool calls made before the failure (they are not undone): read (ok), bash (cancelled)",
        try render.formatCallSummary(a, &.{
            .{ .id = try a.dupe(u8, "1"), .name = "read", .args_preview = try a.dupe(u8, "{}"), .status = .ok },
            .{ .id = try a.dupe(u8, "2"), .name = "bash", .args_preview = try a.dupe(u8, "{}"), .status = .cancelled },
        }),
    );
}

test "CM4 render: the call summary lists calls and statuses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "callSummaries")) |entry| {
        try testing.expectEqualStrings(
            try text(entry, "text"),
            try render.formatCallSummary(a, try calls(a, entry)),
        );
    }

    try testing.expectEqualStrings("No tool calls were made.", try render.formatCallSummary(a, &.{}));
    // A failed call prints Pi's `error`, not pz's `failed` (`execute.js:468-470`).
    try testing.expectEqualStrings(
        "Tool calls made before the failure (they are not undone): bash (error)",
        try render.formatCallSummary(a, &.{
            .{ .id = try a.dupe(u8, "1"), .name = "bash", .args_preview = try a.dupe(u8, "{}"), .status = .failed },
        }),
    );
}

test "CM4 render: timeout, aborted and sandbox failures use Pi's prefixes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "formatErrors")) |entry| {
        try testing.expectEqualStrings(
            try text(entry, "text"),
            try render.formatError(a, try failure(a, entry), try calls(a, entry)),
        );
    }

    // The four heads (`execute.js:322-332`), spelled out.
    try testing.expectEqualStrings("Script timed out: 1000 ms\n\nNo tool calls were made.", try render.formatError(a, .{
        .kind = .timeout,
        .message = try a.dupe(u8, "1000 ms"),
    }, &.{}));
    try testing.expectEqualStrings("Script aborted: aborted\n\nNo tool calls were made.", try render.formatError(a, .{
        .kind = .aborted,
        .message = try a.dupe(u8, "aborted"),
    }, &.{}));
    try testing.expectEqualStrings("Script sandbox failed: broken\n\nNo tool calls were made.", try render.formatError(a, .{
        .kind = .sandbox,
        .message = try a.dupe(u8, "broken"),
    }, &.{}));
    try testing.expectEqualStrings("Error: boom\n\nNo tool calls were made.", try render.formatError(a, .{
        .kind = .script,
        .message = try a.dupe(u8, "boom"),
    }, &.{}));
    // A script failure with a stack prints the stack, not `name: message`.
    try testing.expectEqualStrings("TypeError: boom\n    at script:1:1\n\nNo tool calls were made.", try render.formatError(a, .{
        .kind = .script,
        .message = try a.dupe(u8, "boom"),
        .name = try a.dupe(u8, "TypeError"),
        .stack = try a.dupe(u8, "TypeError: boom\n    at script:1:1"),
    }, &.{}));
}

test "CM4 render: output over the token budget keeps head and tail and names the file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "truncations")) |entry| {
        const label = try text(entry, "label");
        var files: FakeFiles = .{ .a = a };
        if (std.mem.eql(u8, label, "spill-fails")) files.fail = "the disk is full";
        const truncated = try render.truncateOutput(a, try items(a, entry, "input"), try integer(entry, "maxTokens"), files.sink());
        expectItems(try array(entry, "items"), truncated.items) catch |err| {
            std.debug.print("CM4 truncate {s} differs from Pi\n", .{label});
            return err;
        };
        const expected_path = field(entry, "fullOutputPath");
        if (expected_path == .null) {
            try testing.expect(truncated.full_output_path == null);
        } else {
            try testing.expectEqualStrings(try text(entry, "fullOutputPath"), truncated.full_output_path.?);
        }
        try expectFiles(try array(entry, "files"), files.written.items);
    }

    // The plan's own case: a budget of 20 tokens (80 characters) over 200 characters of output.
    var files: FakeFiles = .{ .a = a };
    const long = try a.alloc(u8, 200);
    @memset(long, 'x');
    const truncated = try render.truncateOutput(a, &.{.{ .text = long }}, 20, files.sink());
    try testing.expectEqualStrings(
        "Warning: truncated output (original token count: 50)\nTotal output lines: 1\n\n" ++
            "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx…30 tokens truncated…xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++
            "\n\n[Full output: /tmp/pi-codemode-0.txt (read with offset/limit)]",
        truncated.items[0].text,
    );
    try testing.expectEqualStrings("/tmp/pi-codemode-0.txt", truncated.full_output_path.?);
    try testing.expectEqualStrings(long, files.written.items[0].data);
}

test "CM4 render: a spilled file that cannot be written is named in the text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long = try a.alloc(u8, 200);
    @memset(long, 'x');
    var files: FakeFiles = .{ .a = a, .fail = "the disk is full" };
    const truncated = try render.truncateOutput(a, &.{.{ .text = long }}, 20, files.sink());
    try testing.expect(std.mem.endsWith(
        u8,
        truncated.items[0].text,
        "\n\n[Could not save the full output: the disk is full]",
    ));
    // No spilled file is named when the write failed.
    try testing.expect(truncated.full_output_path == null);

    // The same through a whole script: the text says the save failed and no path is reported.
    var script_files: FakeFiles = .{ .a = a, .fail = "the disk is full" };
    const rendered = try render.assemble(a, .{
        .ok = true,
        .output = &.{.{ .text = long }},
        .elapsed_ms = 250,
        .max_output_tokens = 20,
        .files = script_files.sink(),
    });
    try testing.expect(std.mem.indexOf(u8, rendered.items[1].text, "[Could not save the full output: the disk is full]") != null);
    try testing.expect(rendered.full_output_path == null);
}

test "CM4 render: images are saved and labelled before the image item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // `formatSize`: `<1024` bytes as `NB`, then one decimal of KB and MB.
    for (try array(root, "sizes")) |entry| {
        try testing.expectEqualStrings(try text(entry, "text"), try render.formatSize(a, try integer(entry, "bytes")));
    }

    for (try array(root, "images")) |entry| {
        const label = try text(entry, "label");
        var files: FakeFiles = .{ .a = a };
        if (field(entry, "writeFailure") != .null) files.fail = try text(entry, "writeFailure");
        if (field(entry, "error") != .null) {
            // An image type Pi has no extension for is an error, not a label (`execute.js:360-361`).
            try testing.expectError(error.UnsupportedImageType, render.saveImages(a, try items(a, entry, "input"), files.sink()));
            continue;
        }
        const saved = try render.saveImages(a, try items(a, entry, "input"), files.sink());
        try expectItems(try array(entry, "saved"), saved);
        // The same image twice is written once; a failing write still records the attempt.
        try expectFiles(try array(entry, "files"), files.written.items);
        _ = label;
    }

    // Pi's own message for the untyped image.
    try testing.expectEqualStrings(
        "No file extension for image type image/x-icon",
        try render.unsupportedImageTypeMessage(a, "image/x-icon"),
    );

    // The label, spelled out: `[Image saved to <path> (<mime>, <size>)]` then the image itself.
    var files: FakeFiles = .{ .a = a };
    const saved = try render.saveImages(a, &.{.{ .image = .{
        .data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
        .mime_type = "image/png",
    } }}, files.sink());
    try testing.expectEqual(@as(usize, 2), saved.len);
    try testing.expectEqualStrings("[Image saved to /tmp/pi-codemode-0.png (image/png, 70B)]", saved[0].text);
    try testing.expectEqualStrings("image/png", saved[1].image.mime_type);
}

test "CM4 render: valueText renders the returned value as Pi's text()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "valueTexts")) |entry| {
        const json = try std.json.Stringify.valueAlloc(a, field(entry, "value"), .{});
        try testing.expectEqualStrings(try text(entry, "text"), try render.valueText(a, json));
    }

    // A string is its own text; anything else is the compact JSON Pi's `JSON.stringify` gives.
    try testing.expectEqualStrings("hi", try render.valueText(a, "\"hi\""));
    try testing.expectEqualStrings("{\"a\":1}", try render.valueText(a, "{\"a\": 1}"));
    try testing.expectEqualStrings("null", try render.valueText(a, "null"));
}

test "CM4 render: a script error payload decodes to Pi's failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    for (try array(root, "scriptErrors")) |entry| {
        const outcome = try render.parseScriptError(a, try text(entry, "json"));
        switch (outcome) {
            .failure => |got| {
                const want = field(entry, "failure");
                try testing.expectEqualStrings("script", try text(want, "kind"));
                try testing.expectEqualStrings(try text(want, "message"), got.message);
                try testing.expectEqual(field(want, "stack") == .null, got.stack == null);
                if (got.stack) |stack| try testing.expectEqualStrings(try text(want, "stack"), stack);
                try testing.expectEqual(field(want, "name") == .null, got.name == null);
                if (got.name) |name| try testing.expectEqualStrings(try text(want, "name"), name);
            },
            .invalid => |problem| {
                try testing.expect(field(entry, "error") != .null);
                try testing.expectEqualStrings(try text(entry, "error"), problem);
            },
        }
    }
}

test "CM4 render: a whole script's content is Pi's, item for item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    const scripts = try array(root, "scripts");
    try testing.expect(scripts.len >= 20);
    for (scripts) |entry| {
        const label = try text(entry, "label");
        var files: FakeFiles = .{ .a = a };
        if (field(entry, "writeFailure") != .null) files.fail = try text(entry, "writeFailure");

        const result = field(entry, "result");
        const ok = try boolean(result, "ok");
        const value = field(entry, "valueJson");
        const max_tokens = field(entry, "maxOutputTokens");
        const rendered = render.assemble(a, .{
            .ok = ok,
            .failure = if (ok) null else try failure(a, result),
            .value_json = if (value == .null) null else try text(entry, "valueJson"),
            .output = try items(a, result, "output"),
            .calls = try calls(a, result),
            .elapsed_ms = try integer(entry, "wallMs"),
            .max_output_tokens = if (max_tokens == .null) render.DEFAULT_MAX_OUTPUT_TOKENS else @intCast(max_tokens.integer),
            .files = files.sink(),
        }) catch |err| {
            std.debug.print("CM4 script {s}: {t}\n", .{ label, err });
            return err;
        };

        // The header, then every item Pi sends.
        const content = try array(entry, "content");
        try testing.expectEqual(content.len, rendered.items.len);
        for (content, rendered.items) |want, got| {
            switch (got) {
                .text => |value_text| {
                    try testing.expectEqualStrings("text", try text(want, "type"));
                    testing.expectEqualStrings(try text(want, "text"), value_text) catch |err| {
                        std.debug.print("CM4 script {s}: content differs from Pi\n", .{label});
                        return err;
                    };
                },
                .console => return error.UnexpectedConsoleItem,
                .image => |image_value| {
                    try testing.expectEqualStrings("image", try text(want, "type"));
                    try testing.expectEqualStrings(try text(want, "mimeType"), image_value.mime_type);
                    try testing.expectEqualStrings(try text(want, "data"), image_value.data);
                },
            }
        }

        // `details.fullOutputPath`.
        const path = field(entry, "fullOutputPath");
        if (path == .null) {
            try testing.expect(rendered.full_output_path == null);
        } else {
            try testing.expectEqualStrings(try text(entry, "fullOutputPath"), rendered.full_output_path.?);
        }

        // The files Pi's `writeOutputFile` received, in order.
        try expectFiles(try array(entry, "files"), files.written.items);
    }
}
