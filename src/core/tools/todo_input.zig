//! Fixed native raw-argument boundary around the reviewed `todo_args.prepare`.
//!
//! The input is one complete JSON text. A bounded streaming preflight enforces
//! the native raw budgets before any tree exists; only then is the text parsed
//! (numbers kept as lexemes, duplicate keys last-wins in first position) and
//! handed to the unchanged semantic `todo_args.prepare`. The raw parse graph is
//! released before the independently owned `Prepared` is returned.
const std = @import("std");
const todo_args = @import("todo_args.zig");

pub const Error = todo_args.Error || error{InvalidRawJson};

const raw_limit = 16 * 1024 * 1024;
const depth_limit = 32;
const value_limit = 65_536;
const storage_limit = 1024 * 1024;

pub fn prepare(alloc: std.mem.Allocator, tool: todo_args.Tool, raw: []const u8) Error!todo_args.Prepared {
    try preflight(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
        .max_value_len = storage_limit,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidRawJson,
    };
    defer parsed.deinit();
    return todo_args.prepare(alloc, tool, parsed.value);
}

// Bounded work before any tree allocation: a fixed local scanner allocator, a
// fixed frame ledger, and counters over every raw occurrence (including keys
// and values later overwritten by duplicate fields).
pub fn preflight(raw: []const u8) Error!void {
    if (raw.len > raw_limit) return error.InputLimit;
    // The scanner stack needs one bit per container level; the scanner pushes
    // before it returns an opening token, so level 33 must fit to be rejected.
    var scanner_buffer: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scanner_buffer);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), raw);
    defer scanner.deinit();
    scanner.ensureTotalStackCapacity(depth_limit + 1) catch return error.OutOfMemory;

    var is_object: [depth_limit]bool = undefined;
    var expect_key: [depth_limit]bool = undefined;
    var depth: usize = 0;
    var values: usize = 0;
    var storage: usize = 0;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidRawJson,
        };
        switch (token) {
            .object_begin, .array_begin => {
                if (depth == depth_limit) return error.InputLimit;
                if (values == value_limit) return error.InputLimit;
                values += 1;
                is_object[depth] = token == .object_begin;
                expect_key[depth] = true;
                depth += 1;
            },
            .object_end, .array_end => {
                depth -= 1;
                if (depth > 0 and is_object[depth - 1]) expect_key[depth - 1] = true;
            },
            .true, .false, .null => {
                if (values == value_limit) return error.InputLimit;
                values += 1;
                if (depth > 0 and is_object[depth - 1]) expect_key[depth - 1] = true;
            },
            .number => |lexeme| {
                if (lexeme.len > storage_limit - storage) return error.InputLimit;
                storage += lexeme.len;
                if (values == value_limit) return error.InputLimit;
                values += 1;
                if (depth > 0 and is_object[depth - 1]) expect_key[depth - 1] = true;
            },
            .partial_number => |lexeme| {
                if (lexeme.len > storage_limit - storage) return error.InputLimit;
                storage += lexeme.len;
            },
            .partial_string => |bytes| {
                if (bytes.len > storage_limit - storage) return error.InputLimit;
                storage += bytes.len;
            },
            .partial_string_escaped_1 => {
                if (1 > storage_limit - storage) return error.InputLimit;
                storage += 1;
            },
            .partial_string_escaped_2 => {
                if (2 > storage_limit - storage) return error.InputLimit;
                storage += 2;
            },
            .partial_string_escaped_3 => {
                if (3 > storage_limit - storage) return error.InputLimit;
                storage += 3;
            },
            .partial_string_escaped_4 => {
                if (4 > storage_limit - storage) return error.InputLimit;
                storage += 4;
            },
            .string => |bytes| {
                if (bytes.len > storage_limit - storage) return error.InputLimit;
                storage += bytes.len;
                if (depth > 0 and is_object[depth - 1]) {
                    if (expect_key[depth - 1]) {
                        // An object key completes: it is storage, not a value.
                        expect_key[depth - 1] = false;
                        continue;
                    }
                    expect_key[depth - 1] = true;
                }
                if (values == value_limit) return error.InputLimit;
                values += 1;
            },
            .allocated_number, .allocated_string => return error.InvalidRawJson,
            .end_of_document => return,
        }
    }
}

// P15I FROZEN TEST AND HELPER SUFFIX -- production work stays above this marker.
// Expectations below are literal installed observations (todo_args_reference.json),
// hand-written decoded bytes, or independently constructed raw-boundary inputs.
// No expected result is computed by production helpers.
const p15i_alloc = std.testing.allocator;
const P15iValue = std.json.Value;
const P15iState = @import("todo.zig").State;
const p15i_mib: usize = 1024 * 1024;

const P15iRaw = struct {
    list: std.ArrayList(u8) = .empty,

    fn deinit(self: *P15iRaw) void {
        self.list.deinit(p15i_alloc);
    }

    fn add(self: *P15iRaw, part: []const u8) !void {
        try self.list.appendSlice(p15i_alloc, part);
    }

    fn rep(self: *P15iRaw, part: []const u8, count: usize) !void {
        try self.list.ensureUnusedCapacity(p15i_alloc, part.len * count);
        for (0..count) |_| self.list.appendSliceAssumeCapacity(part);
    }

    fn fill(self: *P15iRaw, byte: u8, count: usize) !void {
        try self.list.appendNTimes(p15i_alloc, byte, count);
    }

    fn text(self: *const P15iRaw) []const u8 {
        return self.list.items;
    }
};

fn p15iField(value: P15iValue, name: []const u8) P15iValue {
    return value.object.get(name).?;
}

fn p15iIs(value: P15iValue, text: []const u8) bool {
    return std.mem.eql(u8, value.string, text);
}

fn p15iTool(case: P15iValue) todo_args.Tool {
    return std.meta.stringToEnum(todo_args.Tool, p15iField(case, "tool").string).?;
}

// Accepted: the private preflight and the public adapter both admit the text
// and the semantic read of a plain object is valid.
fn p15iAccept(raw: []const u8) !void {
    try preflight(raw);
    var prepared = try prepare(p15i_alloc, .todo_read, raw);
    defer prepared.deinit();
    try std.testing.expect(prepared.outcome == .valid);
}

// Rejected before any caller-allocator use: the failing allocator would have
// failed its very first request, and the induced-failure flag proves none came.
fn p15iReject(expected: anyerror, raw: []const u8) !void {
    try std.testing.expectError(expected, preflight(raw));
    for ([_]todo_args.Tool{ .todo_read, .todo_write }) |tool| {
        var failing = std.testing.FailingAllocator.init(p15i_alloc, .{ .fail_index = 0 });
        try std.testing.expectError(expected, prepare(failing.allocator(), tool, raw));
        try std.testing.expect(!failing.has_induced_failure);
    }
}

fn p15iExpectInvalid(tool: todo_args.Tool, raw: []const u8, expected: []const u8) !void {
    var prepared = try prepare(p15i_alloc, tool, raw);
    defer prepared.deinit();
    try std.testing.expect(prepared.outcome == .invalid);
    try std.testing.expectEqualStrings(expected, prepared.outcome.invalid);
}

fn p15iExpectState(raw: []const u8, expected: []const u8) !void {
    var prepared = try prepare(p15i_alloc, .todo_write, raw);
    defer prepared.deinit();
    try std.testing.expect(prepared.outcome == .valid);
    try std.testing.expectEqualStrings(expected, prepared.outcome.valid.state_json.?);
}

test "P15I raw bytes limit exact and plus one reject before allocation" {
    const limit = 16 * p15i_mib;
    {
        // `{}` plus JSON whitespace to exactly 16 MiB.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{}");
        try raw.fill(' ', limit - 2);
        try std.testing.expectEqual(limit, raw.text().len);
        try p15iAccept(raw.text());
    }
    {
        // Leading whitespace: the object sits at the very end of the budget.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.fill('\n', limit - 2);
        try raw.add("{}");
        try std.testing.expectEqual(limit, raw.text().len);
        try p15iAccept(raw.text());
    }
    {
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{}");
        try raw.fill(' ', limit - 1);
        try std.testing.expectEqual(limit + 1, raw.text().len);
        try p15iReject(error.InputLimit, raw.text());
    }
    {
        // Size is judged before grammar: oversize garbage is a limit error.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.fill('x', limit + 1);
        try p15iReject(error.InputLimit, raw.text());
    }
}

test "P15I raw depth limit counts the root and overwritten containers" {
    const Shape = struct { open: []const u8, close: []const u8 };
    for ([_]Shape{ .{ .open = "[", .close = "]" }, .{ .open = "{\"x\":", .close = "}" } }) |shape| {
        // Root object plus 31 nested containers is depth 32; one more is 33.
        for ([_]usize{ 31, 32 }) |count| {
            var raw: P15iRaw = .{};
            defer raw.deinit();
            try raw.add("{\"x\":");
            try raw.rep(shape.open, count);
            try raw.add("null");
            try raw.rep(shape.close, count);
            try raw.add("}");
            if (count == 31) try p15iAccept(raw.text()) else try p15iReject(error.InputLimit, raw.text());
        }
    }
    {
        // The deep value is overwritten by a shallow duplicate; raw depth still counts.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"x\":");
        try raw.rep("[", 33);
        try raw.add("null");
        try raw.rep("]", 33);
        try raw.add(",\"x\":null}");
        try p15iReject(error.InputLimit, raw.text());
    }
    {
        // Same shape at depth 32 is admitted even though a duplicate follows.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"x\":");
        try raw.rep("[", 31);
        try raw.add("null");
        try raw.rep("]", 31);
        try raw.add(",\"x\":null}");
        try p15iAccept(raw.text());
    }
    {
        // Pathologically deep input is rejected by count, not by stack exhaustion.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"x\":");
        try raw.rep("[", 100_000);
        try raw.add("null");
        try raw.rep("]", 100_000);
        try raw.add("}");
        try p15iReject(error.InputLimit, raw.text());
    }
}

// `{"x":[ITEM,ITEM,...]}` with exactly `count` items.
fn p15iItemsDoc(raw: *P15iRaw, item: []const u8, count: usize) !void {
    try raw.add("{\"x\":[");
    for (0..count) |i| {
        if (i != 0) try raw.add(",");
        try raw.add(item);
    }
    try raw.add("]}");
}

test "P15I raw value limit counts every occurrence including overwritten duplicates" {
    // Root object + array = 2 values, so 65,534 items reach exactly 65,536.
    for ([_][]const u8{ "null", "\"\"", "[]", "{}", "0", "true" }) |item| {
        var exact: P15iRaw = .{};
        defer exact.deinit();
        try p15iItemsDoc(&exact, item, 65_534);
        try p15iAccept(exact.text());
        var over: P15iRaw = .{};
        defer over.deinit();
        try p15iItemsDoc(&over, item, 65_535);
        try p15iReject(error.InputLimit, over.text());
    }
    {
        // Root + 65,535 duplicate `"x":null` values is exactly 65,536 although
        // the collapsed tree has two values.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{");
        try raw.rep("\"x\":null,", 65_534);
        try raw.add("\"x\":null}");
        try p15iAccept(raw.text());
    }
    {
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{");
        try raw.rep("\"x\":null,", 65_535);
        try raw.add("\"x\":null}");
        try p15iReject(error.InputLimit, raw.text());
    }
    {
        // A full-size array overwritten by a later scalar still consumed its budget.
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"x\":[");
        try raw.rep("null,", 65_533);
        try raw.add("null],\"x\":0}");
        try p15iReject(error.InputLimit, raw.text());
    }
    // Object keys are not values: 65,535 distinct pairs are 65,536 values.
    for ([_]usize{ 65_535, 65_536 }) |pairs| {
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{");
        for (0..pairs) |i| {
            var piece: [32]u8 = undefined;
            const part = try std.fmt.bufPrint(&piece, "{s}\"k{d}\":null", .{ if (i == 0) "" else ",", i });
            try raw.add(part);
        }
        try raw.add("}");
        if (pairs == 65_535) try p15iAccept(raw.text()) else try p15iReject(error.InputLimit, raw.text());
    }
}

// `{KEY:"UNIT*count TAIL EXTRA*'a'"}`
const P15iStr = struct { key: []const u8, unit: []const u8, count: usize, tail: []const u8 };

fn p15iStrDoc(raw: *P15iRaw, spec: P15iStr, extra: usize) !void {
    try raw.add("{");
    try raw.add(spec.key);
    try raw.add(":\"");
    try raw.rep(spec.unit, spec.count);
    try raw.add(spec.tail);
    try raw.fill('a', extra);
    try raw.add("\"}");
}

test "P15I raw storage limit counts decoded keys strings and numeric lexemes" {
    const one_mib = p15i_mib;
    const specs = [_]P15iStr{
        // Key `x` (1 byte) + 1 MiB - 1 decoded bytes.
        .{ .key = "\"x\"", .unit = "a", .count = one_mib - 1, .tail = "" },
        // Every decoded byte spelled as a six byte escape (below 16 MiB raw).
        .{ .key = "\"x\"", .unit = "\\u0061", .count = one_mib - 1, .tail = "" },
        .{ .key = "\"x\"", .unit = "\\n", .count = one_mib - 1, .tail = "" },
        // Escaped key decodes to one byte.
        .{ .key = "\"\\u0078\"", .unit = "a", .count = one_mib - 1, .tail = "" },
        // Two, three and four byte UTF-8 contribute their decoded byte length.
        .{ .key = "\"x\"", .unit = "\xc3\xa9", .count = 524_287, .tail = "a" },
        .{ .key = "\"x\"", .unit = "\xe2\x80\xa8", .count = 349_525, .tail = "" },
        .{ .key = "\"x\"", .unit = "\xf0\x9f\x98\x80", .count = 262_143, .tail = "aaa" },
        // Escaped surrogate pairs decode to four UTF-8 bytes each.
        .{ .key = "\"x\"", .unit = "\\ud83d\\ude00", .count = 262_143, .tail = "aaa" },
    };
    for (specs) |spec| {
        var exact: P15iRaw = .{};
        defer exact.deinit();
        try p15iStrDoc(&exact, spec, 0);
        try std.testing.expect(exact.text().len <= 16 * p15i_mib);
        try p15iAccept(exact.text());
        var over: P15iRaw = .{};
        defer over.deinit();
        try p15iStrDoc(&over, spec, 1);
        try p15iReject(error.InputLimit, over.text());
    }
    // Numeric lexeme: key `x` + `0.` + 1 MiB - 3 zeros is exactly 1 MiB.
    for ([_]usize{ one_mib - 3, one_mib - 2 }) |zeros| {
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"x\":0.");
        try raw.fill('0', zeros);
        try raw.add("}");
        if (zeros == one_mib - 3) try p15iAccept(raw.text()) else try p15iReject(error.InputLimit, raw.text());
    }
    // Mixed keys (2 + 1), string (524,288) and lexeme (524,285) are exactly 1 MiB.
    for ([_]usize{ 524_283, 524_284 }) |zeros| {
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"ab\":\"");
        try raw.fill('a', 524_288);
        try raw.add("\",\"c\":0.");
        try raw.fill('0', zeros);
        try raw.add("}");
        if (zeros == 524_283) try p15iAccept(raw.text()) else try p15iReject(error.InputLimit, raw.text());
    }
    // Overwritten duplicate strings: both occurrences and both keys count.
    for ([_]usize{ 524_287, 524_288 }) |second| {
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"x\":\"");
        try raw.fill('a', 524_287);
        try raw.add("\",\"x\":\"");
        try raw.fill('a', second);
        try raw.add("\"}");
        if (second == 524_287) try p15iAccept(raw.text()) else try p15iReject(error.InputLimit, raw.text());
    }
    // An overwritten numeric lexeme still consumed storage: 1 + (2 + zeros) + 1.
    for ([_]usize{ one_mib - 4, one_mib - 3 }) |zeros| {
        var raw: P15iRaw = .{};
        defer raw.deinit();
        try raw.add("{\"x\":0.");
        try raw.fill('0', zeros);
        try raw.add(",\"x\":null}");
        if (zeros == one_mib - 4) try p15iAccept(raw.text()) else try p15iReject(error.InputLimit, raw.text());
    }
}

test "P15I complete raw grammar rejects malformed trailing and invalid UTF8 input" {
    const invalid = [_][]const u8{
        // Empty, incomplete and trailing text.
        "",                 " ",                 "\n\t",             "{",                    "}",                "[",
        "{\"x\"",           "{\"x\":",           "{\"x\":1",         "{\"x\":1,",            "{\"x\" 1}",        "{\"x\":1 \"y\":2}",
        "{} {}",            "{}x",               "{}}",              "[]]",                  "{}\x00",           "{}//c",
        "/*c*/{}",          "\xef\xbb\xbf{}",
        // Structural grammar.
        "{,}",              "{\"x\":1,}",        "[1,]",             "[,1]",                 "{x:1}",            "{'x':1}",
        "{\"x\":'y'}",
        // Number grammar.
        "{\"x\":01}",       "{\"x\":-}",         "{\"x\":+1}",       "{\"x\":.5}",           "{\"x\":1.}",       "{\"x\":1e}",
        "{\"x\":1e+}",      "{\"x\":0x10}",      "{\"x\":1_0}",      "{\"x\":--1}",          "{\"x\":Infinity}", "{\"x\":-Infinity}",
        "{\"x\":NaN}",
        // Literals.
        "{\"x\":tru}",      "{\"x\":nul}",       "{\"x\":True}",     "{\"x\":falsey}",
        // String grammar and bad escapes.
        "{\"x\":\"\\q\"}",  "{\"x\":\"\\u12\"}", "{\"x\":\"\\u12G4\"}", "{\"x\":\"a\nb\"}", "{\"x\":\"a\tb\"}", "{\"x\":\"open}",
        // Invalid UTF-8 in values, keys and outside strings.
        "{\"x\":\"\xff\"}", "{\"x\":\"\xc0\xaf\"}", "{\"x\":\"\xe2\x82\"}", "{\"x\":\"\xed\xa0\x80\"}", "{\"x\":\"\xed\xbf\xbf\"}", "{\"x\":\"\xf4\x90\x80\x80\"}",
        "{\"x\":\"\x80\"}", "{\"x\":\"\xf0\x80\x80\x80\"}", "{\"x\":\"\xe0\x80\x80\"}", "{\"\xff\":1}", "\xff{}",   "{\"x\":1}\xff",
        // Unpaired surrogate escapes are a native boundary (open UTF-16 domain).
        "{\"x\":\"\\ud800\"}", "{\"x\":\"\\udbff\"}", "{\"x\":\"\\udc00\"}", "{\"x\":\"\\udfff\"}", "{\"x\":\"\\uD800\"}", "{\"x\":\"\\ud800x\"}",
        "{\"x\":\"\\ud800\\u0041\"}", "{\"x\":\"\\ud800\\ud800\"}", "{\"x\":\"\\udc00\\ud800\"}", "{\"x\":\"x\\ud83d\"}", "{\"\\ud800\":1}",
    };
    for (invalid) |raw| try p15iReject(error.InvalidRawJson, raw);

    const valid = [_][]const u8{
        "{}",
        " {} ",
        "\t\r\n{}\n",
        "{\"x\":null}",
        "{\"x\":[]}",
        "{\"x\":{}}",
        "{\"x\":-0.0e+10}",
        "{\"x\":1E5}",
        "{\"x\":true,\"y\":false}",
        "{\"x\":\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"}",
        "{\"\\u0078\":\"\\u00e9\"}",
        "{\"x\":\"\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80\xe2\x80\xa8\xe2\x80\xa9\"}",
        "{\"\xc3\xa9\":1}",
    };
    for (valid) |raw| try p15iAccept(raw);

    // Any complete JSON value reaches semantic validation; non-objects are a
    // schema result, not a raw failure.
    for ([_][]const u8{ "null", "true", "1", "\"s\"", "[]", "[1,{\"x\":2}]" }) |raw| {
        try preflight(raw);
        var prepared = try prepare(p15i_alloc, .todo_read, raw);
        defer prepared.deinit();
        try std.testing.expect(prepared.outcome == .invalid);
    }

    // The two excluded fixture records stay native unsupported (not parity).
    const fixture = try std.json.parseFromSlice(P15iValue, p15i_alloc, @embedFile("todo_args_reference.json"), .{});
    defer fixture.deinit();
    var excluded: usize = 0;
    var high = false;
    var low = false;
    for (p15iField(fixture.value, "cases").array.items) |case| {
        if (!p15iIs(p15iField(case, "domain"), "raw-utf16-excluded")) continue;
        const name = p15iField(case, "name").string;
        if (std.mem.eql(u8, name, "lone-high-surrogate-valid-raw-boundary")) {
            high = true;
        } else if (std.mem.eql(u8, name, "lone-low-surrogate-original-error-raw-boundary")) {
            low = true;
        } else return error.TestUnexpectedResult;
        try std.testing.expect(p15iField(case, "exclusionReason").string.len != 0);
        try p15iReject(error.InvalidRawJson, p15iField(case, "rawArgumentsJson").string);
        excluded += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), excluded);
    try std.testing.expect(high and low);
}

test "P15I escapes and paired Unicode decode into the prepared graph" {
    const decoded = "a\"\\/\x08\x0c\n\r\tA\xc3\xa9\xe2\x80\xa8\xe2\x80\xa9\xf0\x9f\x98\x80";
    const raw =
        \\{"todos":[{"content":"a\"\\\/\b\f\n\r\t\u0041\u00e9\u2028\u2029\ud83d\ude00","status":"pending"}]}
    ;
    var prepared = try prepare(p15i_alloc, .todo_write, raw);
    defer prepared.deinit();
    try std.testing.expect(prepared.outcome == .valid);
    const valid = prepared.outcome.valid;
    const row = p15iField(valid.normalized, "todos").array.items[0];
    try std.testing.expectEqualStrings(decoded, p15iField(row, "content").string);
    const state = try std.json.parseFromSlice(P15iValue, p15i_alloc, valid.state_json.?, .{});
    defer state.deinit();
    try std.testing.expectEqualStrings(decoded, p15iField(p15iField(state.value, "todos").array.items[0], "content").string);

    // Escaped keys decode before the schema is applied.
    try p15iExpectState(
        \\{"\u0074odos":[{"\u0063ontent":"x","st\u0061tus":"pending"}]}
    , "{\"todos\":[{\"content\":\"x\",\"status\":\"pending\"}]}");

    // A paired escape in a key decodes to its four byte UTF-8 form, and the
    // raw 4 byte form decodes identically.
    for ([_][]const u8{
        \\{"k\ud83d\ude00":1}
        ,
        "{\"k\xf0\x9f\x98\x80\":1}",
    }) |doc| {
        var read = try prepare(p15i_alloc, .todo_read, doc);
        defer read.deinit();
        try std.testing.expect(read.outcome == .valid);
        try std.testing.expectEqualStrings("k\xf0\x9f\x98\x80", read.outcome.valid.normalized.object.keys()[0]);
    }
}

test "P15I duplicate decoded keys retain first position and last value" {
    // State: last value wins inside a row and at the top level.
    try p15iExpectState(
        \\{"todos":[{"content":"first","content":"last","status":"wrong","status":"pending"}]}
    , "{\"todos\":[{\"content\":\"last\",\"status\":\"pending\"}]}");
    try p15iExpectState(
        \\{"todos":[{"content":"a","status":"pending","content":"b","status":"completed"}]}
    , "{\"todos\":[{\"content\":\"b\",\"status\":\"completed\"}]}");
    try p15iExpectState(
        \\{"todos":5,"todos":[]}
    , "{\"todos\":[]}");
    try p15iExpectState(
        \\{"todos":[{"content":"c","status":"bogus"}],"todos":[{"content":"c","status":"completed"}]}
    , "{\"todos\":[{\"content\":\"c\",\"status\":\"completed\"}]}");

    // Diagnostics expose property order: the first position keeps the last value.
    try p15iExpectInvalid(.todo_write,
        \\{"b":1,"a":2,"b":3}
    ,
        \\Validation failed for tool "todo_write":
        \\  - todos: must have required properties todos
        \\
        \\Received arguments:
        \\{
        \\  "b": 3,
        \\  "a": 2
        \\}
    );
    // Canonical array-index keys enumerate first in ascending order.
    try p15iExpectInvalid(.todo_write,
        \\{"b":1,"2":"x","a":2,"1":"y","b":3,"2":"z"}
    ,
        \\Validation failed for tool "todo_write":
        \\  - todos: must have required properties todos
        \\
        \\Received arguments:
        \\{
        \\  "1": "y",
        \\  "2": "z",
        \\  "b": 3,
        \\  "a": 2
        \\}
    );
    // Replacement by a different value or container type.
    try p15iExpectInvalid(.todo_write,
        \\{"x":[3],"y":0,"x":{"k":null},"x":"s"}
    ,
        \\Validation failed for tool "todo_write":
        \\  - todos: must have required properties todos
        \\
        \\Received arguments:
        \\{
        \\  "x": "s",
        \\  "y": 0
        \\}
    );
    try p15iExpectInvalid(.todo_write,
        \\{"y":0,"x":1,"x":[3]}
    ,
        \\Validation failed for tool "todo_write":
        \\  - todos: must have required properties todos
        \\
        \\Received arguments:
        \\{
        \\  "y": 0,
        \\  "x": [
        \\    3
        \\  ]
        \\}
    );
    try p15iExpectInvalid(.todo_write,
        \\{"x":{"deep":[1,2]},"y":0,"x":{"k":null}}
    ,
        \\Validation failed for tool "todo_write":
        \\  - todos: must have required properties todos
        \\
        \\Received arguments:
        \\{
        \\  "x": {
        \\    "k": null
        \\  },
        \\  "y": 0
        \\}
    );
    // Escaped-equivalent keys are the same key.
    try p15iExpectInvalid(.todo_write,
        \\{"a":1,"\u0061":2}
    ,
        \\Validation failed for tool "todo_write":
        \\  - todos: must have required properties todos
        \\
        \\Received arguments:
        \\{
        \\  "a": 2
        \\}
    );
    // Read keeps one entry whose value is the last one.
    var read = try prepare(p15i_alloc, .todo_read,
        \\{"x":1,"x":2}
    );
    defer read.deinit();
    try std.testing.expect(read.outcome == .valid);
    const normalized = read.outcome.valid.normalized;
    try std.testing.expectEqual(@as(usize, 1), normalized.object.count());
    try std.testing.expectEqual(@as(u64, 0x4000000000000000), @as(u64, @bitCast(p15iField(normalized, "x").float)));
}

test "P15I raw numbers reach binary64 normalization unchanged" {
    const fixture = try std.json.parseFromSlice(P15iValue, p15i_alloc, @embedFile("todo_args_reference.json"), .{});
    defer fixture.deinit();
    const observations = p15iField(fixture.value, "numericObservations").array.items;
    try std.testing.expectEqual(@as(usize, 32), observations.len);
    for (observations) |observation| {
        const lexeme = p15iField(observation, "rawLexeme").string;
        const bits = try std.fmt.parseInt(u64, p15iField(observation, "binary64HexBE").string, 16);

        // An unknown leaf reaches normalization as the raw lexeme.
        const read_raw = try std.fmt.allocPrint(p15i_alloc, "{{\"x\":{s}}}", .{lexeme});
        defer p15i_alloc.free(read_raw);
        var read = try prepare(p15i_alloc, .todo_read, read_raw);
        defer read.deinit();
        try std.testing.expect(read.outcome == .valid);
        const leaf = p15iField(read.outcome.valid.normalized, "x");
        try std.testing.expect(leaf == .float);
        try std.testing.expectEqual(bits, @as(u64, @bitCast(leaf.float)));

        // A numeric content becomes the JS String(number) text.
        const write_raw = try std.fmt.allocPrint(p15i_alloc, "{{\"todos\":[{{\"content\":{s},\"status\":\"pending\"}}]}}", .{lexeme});
        defer p15i_alloc.free(write_raw);
        var write = try prepare(p15i_alloc, .todo_write, write_raw);
        defer write.deinit();
        try std.testing.expect(write.outcome == .valid);
        const state = try std.json.parseFromSlice(P15iValue, p15i_alloc, write.outcome.valid.state_json.?, .{});
        defer state.deinit();
        try std.testing.expectEqualStrings(
            p15iField(observation, "string").string,
            p15iField(p15iField(state.value, "todos").array.items[0], "content").string,
        );

        // Duplicate keys and nesting do not preconvert the surviving lexeme.
        const dup_raw = try std.fmt.allocPrint(p15i_alloc, "{{\"x\":[1],\"x\":[{s},{s}]}}", .{ lexeme, lexeme });
        defer p15i_alloc.free(dup_raw);
        var dup = try prepare(p15i_alloc, .todo_read, dup_raw);
        defer dup.deinit();
        try std.testing.expect(dup.outcome == .valid);
        const pair = p15iField(dup.outcome.valid.normalized, "x").array.items;
        try std.testing.expectEqual(@as(usize, 2), pair.len);
        for (pair) |item| try std.testing.expectEqual(bits, @as(u64, @bitCast(item.float)));
    }
}

fn p15iExpectOutput(expected: P15iValue, text: []const u8, details: []const u8) !void {
    try std.testing.expectEqualStrings(p15iField(p15iField(expected, "content").array.items[0], "text").string, text);
    const expected_details = try std.json.Stringify.valueAlloc(p15i_alloc, p15iField(expected, "details"), .{});
    defer p15i_alloc.free(expected_details);
    try std.testing.expectEqualStrings(expected_details, details);
}

test "P15I raw corpus prepares all 132 supported cases from raw text" {
    const fixture = try std.json.parseFromSlice(P15iValue, p15i_alloc, @embedFile("todo_args_reference.json"), .{});
    defer fixture.deinit();
    var state = P15iState.init(p15i_alloc);
    defer state.deinit();
    var supported: usize = 0;
    var successes: usize = 0;
    var failures: usize = 0;
    var excluded: usize = 0;
    for (p15iField(fixture.value, "cases").array.items) |case| {
        const raw = p15iField(case, "rawArgumentsJson").string;
        if (p15iIs(p15iField(case, "domain"), "raw-utf16-excluded")) {
            try std.testing.expectError(error.InvalidRawJson, prepare(p15i_alloc, p15iTool(case), raw));
            excluded += 1;
            continue;
        }
        supported += 1;
        var prepared = try prepare(p15i_alloc, p15iTool(case), raw);
        defer prepared.deinit();
        if (p15iIs(p15iField(case, "stage"), "validation")) {
            failures += 1;
            try std.testing.expect(prepared.outcome == .invalid);
            try std.testing.expectEqualStrings(p15iField(case, "message").string, prepared.outcome.invalid);
            continue;
        }
        successes += 1;
        try std.testing.expect(prepared.outcome == .valid);
        const valid = prepared.outcome.valid;
        if (p15iTool(case) == .todo_write) {
            var output = try state.write(valid.state_json.?);
            defer output.deinit();
            try p15iExpectOutput(p15iField(case, "publicResult"), output.text, output.details_json);
            var after = try state.read();
            defer after.deinit();
            try p15iExpectOutput(p15iField(case, "publicReadAfter"), after.text, after.details_json);
        } else {
            try std.testing.expect(valid.state_json == null);
            var current = try state.read();
            defer current.deinit();
            try p15iExpectOutput(p15iField(case, "publicResult"), current.text, current.details_json);
        }
    }
    try std.testing.expectEqual(@as(usize, 132), supported);
    try std.testing.expectEqual(@as(usize, 53), successes);
    try std.testing.expectEqual(@as(usize, 79), failures);
    try std.testing.expectEqual(@as(usize, 2), excluded);
}

fn p15iOomPrepare(alloc: std.mem.Allocator, tool: todo_args.Tool, raw: []const u8, expected: []const u8) !void {
    var prepared = try prepare(alloc, tool, raw);
    defer prepared.deinit();
    switch (prepared.outcome) {
        .invalid => |message| try std.testing.expectEqualStrings(expected, message),
        .valid => |valid| {
            if (valid.state_json) |state| {
                try std.testing.expectEqualStrings(expected, state);
            } else {
                try std.testing.expectEqualStrings("", expected);
            }
        },
    }
}

test "P15I adapter owns data and unwinds every allocation failure" {
    // Prepared owns everything after the raw buffer is poisoned and freed.
    {
        const raw = try p15i_alloc.dupe(u8, "{\"x\":[1,{\"y\":\"z\"}],\"x\":[2,{\"y\":\"w\"}]}");
        var freed = false;
        defer if (!freed) p15i_alloc.free(raw);
        var prepared = try prepare(p15i_alloc, .todo_read, raw);
        defer prepared.deinit();
        @memset(raw, 0xa5);
        p15i_alloc.free(raw);
        freed = true;
        const churn = try p15i_alloc.alloc(u8, 8192);
        defer p15i_alloc.free(churn);
        @memset(churn, 0x5a);
        try std.testing.expect(prepared.outcome == .valid);
        const items = p15iField(prepared.outcome.valid.normalized, "x").array.items;
        try std.testing.expectEqual(@as(usize, 2), items.len);
        try std.testing.expectEqual(@as(u64, 0x4000000000000000), @as(u64, @bitCast(items[0].float)));
        try std.testing.expectEqualStrings("w", p15iField(items[1], "y").string);
    }
    {
        const raw = try p15i_alloc.dupe(u8, "{\"todos\":{\"content\":42,\"status\":\"in_progress\"},\"extra\":{\"k\":[true]}}");
        var freed = false;
        defer if (!freed) p15i_alloc.free(raw);
        var prepared = try prepare(p15i_alloc, .todo_write, raw);
        defer prepared.deinit();
        @memset(raw, 0xa5);
        p15i_alloc.free(raw);
        freed = true;
        try std.testing.expect(prepared.outcome == .valid);
        try std.testing.expectEqualStrings("{\"todos\":[{\"content\":\"42\",\"status\":\"in_progress\"}]}", prepared.outcome.valid.state_json.?);
    }
    {
        const raw = try p15i_alloc.dupe(u8, "{\"todos\":[{\"content\":\"c\"}],\"dup\":1,\"dup\":2}");
        var freed = false;
        defer if (!freed) p15i_alloc.free(raw);
        var prepared = try prepare(p15i_alloc, .todo_write, raw);
        defer prepared.deinit();
        @memset(raw, 0xa5);
        p15i_alloc.free(raw);
        freed = true;
        try std.testing.expect(prepared.outcome == .invalid);
        try std.testing.expectEqualStrings(
            \\Validation failed for tool "todo_write":
            \\  - todos.0.status: must have required properties status
            \\
            \\Received arguments:
            \\{
            \\  "todos": [
            \\    {
            \\      "content": "c"
            \\    }
            \\  ],
            \\  "dup": 2
            \\}
        , prepared.outcome.invalid);
    }
    // Every allocation failure unwinds: raw parse graph, scanner state and Prepared.
    try std.testing.checkAllAllocationFailures(p15i_alloc, p15iOomPrepare, .{
        todo_args.Tool.todo_read,
        "{\"x\":[1,2.5e3,{\"y\":\"z\"}],\"x\":[7,\"\\u00e9\"]}",
        "",
    });
    try std.testing.checkAllAllocationFailures(p15i_alloc, p15iOomPrepare, .{
        todo_args.Tool.todo_write,
        "{\"todos\":{\"content\":4.2e1,\"status\":\"in_progress\",\"id\":{\"n\":[1,2]}},\"todos\":[{\"content\":0.1,\"status\":\"pending\",\"content\":1e21}]}",
        "{\"todos\":[{\"content\":\"1e+21\",\"status\":\"pending\"}]}",
    });
    try std.testing.checkAllAllocationFailures(p15i_alloc, p15iOomPrepare, .{
        todo_args.Tool.todo_write,
        "{\"todos\":[{\"content\":\"c\"}],\"dup\":1,\"dup\":2.50}",
        \\Validation failed for tool "todo_write":
        \\  - todos.0.status: must have required properties status
        \\
        \\Received arguments:
        \\{
        \\  "todos": [
        \\    {
        \\      "content": "c"
        \\    }
        \\  ],
        \\  "dup": 2.5
        \\}
        ,
    });
}
