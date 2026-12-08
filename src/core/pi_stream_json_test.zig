//! Includes the recorded installed-Pi F-JSON oracle (103 cases / 206 public calls).
//! Reference/provenance are exact copies of the lead's Mac recording committed as
//! 1a7a963898c8c1d764a6c1998c28969e0fcb9490, not a Node execution on this host.
//! Typed codec follows tools/core06_oracle/json/codec.mjs: strings/keys are UTF-16
//! units, own object keys sort by those units, numbers distinguish NaN/Inf/-0.
//! The older hand-written tests below remain SOURCE-DERIVED, not oracle receipts.
//! Pi: .parity-notes/pi/pi-ai/dist/utils/json-parse.js:28-112.
//! PJ: .parity-notes/deps-codex-20261026/partial-json/dist/index.js:37-219.
const std = @import("std");

test "H0c item6 streaming charges validation and whitespace preprocessing before fallback" {
    const pj = @import("pi_stream_json.zig");
    for ([_]usize{ 0, 1, 5 }) |quota| {
        try std.testing.expectError(error.LimitExceeded, pj.parseStreamingJson(std.testing.allocator, " \t\n", .{ .max_work_bytes = quota }));
    }
    try std.testing.expectError(error.LimitExceeded, pj.parseStreamingJson(std.testing.allocator, "\xff", .{ .max_work_bytes = 0 }));
    try std.testing.expectError(error.LimitExceeded, pj.parseStreamingJson(std.testing.allocator, "{}", .{ .max_work_bytes = 5 }));
    var whitespace = try pj.parseStreamingJson(std.testing.allocator, " \t\n", .{ .max_work_bytes = 6 });
    defer whitespace.deinit();
    try std.testing.expectEqual(@as(usize, 0), whitespace.value.object.keys().len);
    var object = try pj.parseStreamingJson(std.testing.allocator, "{}", .{ .max_work_bytes = 6 });
    defer object.deinit();
    try std.testing.expectEqual(@as(usize, 0), object.value.object.keys().len);
}

test "H0c item6 strict public APIs charge before validation and parsing" {
    const pj = @import("pi_stream_json.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.LimitExceeded, pj.parseStrict(std.testing.allocator, "\xff", .{ .max_work_bytes = 0 }));
    try std.testing.expectError(error.LimitExceeded, pj.validateStrict("\xff", .{ .max_work_bytes = 0 }));
    try std.testing.expectError(error.LimitExceeded, pj.parseDocumentLeaky(arena.allocator(), "\xff", .{ .max_work_bytes = 0 }));
    try std.testing.expectError(error.LimitExceeded, pj.parseStrict(std.testing.allocator, "{}", .{ .max_work_bytes = 3 }));
    try std.testing.expectError(error.LimitExceeded, pj.validateStrict("{}", .{ .max_work_bytes = 3 }));
    try std.testing.expectError(error.LimitExceeded, pj.parseDocumentLeaky(arena.allocator(), "{}", .{ .max_work_bytes = 3 }));
    var parsed = try pj.parseStrict(std.testing.allocator, "{}", .{ .max_work_bytes = 4 });
    defer parsed.deinit();
    try pj.validateStrict("{}", .{ .max_work_bytes = 4 });
    _ = try pj.parseDocumentLeaky(arena.allocator(), "1", .{ .max_work_bytes = 3 });
}

test "H0 review F3 clone refuses noncanonical keys without restricting concatenated values" {
    const pj = @import("pi_stream_json.zig");
    var object: pj.Object = .{};
    defer object.properties.deinit(std.testing.allocator);
    try object.properties.put(std.testing.allocator, "\xed\xa0\x80\xed\xb0\x80", .null);
    try std.testing.expectError(error.InvalidUtf8, pj.clone(std.testing.allocator, .{ .object = object }, .{}));
    var value = try pj.clone(std.testing.allocator, .{ .string = "\xed\xa0\x80\xed\xb0\x80" }, .{});
    defer value.deinit();
    try std.testing.expectEqualStrings("\xed\xa0\x80\xed\xb0\x80", value.value.string);
}

test "H0 review F3 programmatic noncanonical keys must reject or preserve JS identity" {
    const pj = @import("pi_stream_json.zig");
    const alloc = std.testing.allocator;
    var object: pj.Object = .{};
    defer object.properties.deinit(alloc);
    // Both spell the same UTF16 units. This deliberately probes a constructor
    // outside the documented canonical-key invariant, not accepted parser input.
    try object.properties.put(alloc, "\xed\xa0\x80\xed\xb0\x80", .{ .number = 1 });
    try object.properties.put(alloc, "\xf0\x90\x80\x80", .{ .number = 2 });
    const encoded = pj.stringify(alloc, .{ .object = object }, .{}) catch |err| switch (err) {
        error.InvalidUtf8 => return,
        else => return err,
    };
    defer alloc.free(encoded);
    var reloaded = try pj.parseStrict(alloc, encoded, .{});
    defer reloaded.deinit();
    try std.testing.expectEqual(object.keys().len, reloaded.value.object.keys().len);
}

test "H0 review F3 canonical scalar and lone unit keys remain distinct" {
    const pj = @import("pi_stream_json.zig");
    const alloc = std.testing.allocator;
    var parsed = try pj.parseStrict(alloc, "{\"\\ud800\\udc00\":1,\"\\ud800\":2,\"\\udc00\":3}", .{});
    defer parsed.deinit();
    const encoded = try pj.stringify(alloc, parsed.value, .{});
    defer alloc.free(encoded);
    var reloaded = try pj.parseStrict(alloc, encoded, .{});
    defer reloaded.deinit();
    try std.testing.expectEqual(@as(usize, 3), reloaded.value.object.keys().len);
    try std.testing.expectEqual(@as(f64, 1), reloaded.value.object.get("\xf0\x90\x80\x80").?.number);
    const pair_value = try pj.stringify(alloc, .{ .string = "\xed\xa0\x80\xed\xb0\x80" }, .{});
    defer alloc.free(pair_value);
    try std.testing.expectEqualStrings("\"\xf0\x90\x80\x80\"", pair_value);
}
const sut = @import("pi_stream_json.zig");
const oh = @import("ohsnap"){};
const json = @import("json.zig");
const jstext = @import("jstext.zig");
const a = std.testing.allocator;

test "H0 document projection owns lexemes strings and insertion order without binary64 narrowing" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const input = try a.dupe(u8, "{\"2\":9007199254740993,\"1\":1e400,\"neg\":-0,\"tiny\":1e-9999,\"__proto__\":{\"\\ud800\":\"\\udc00\"}}");
    defer a.free(input);
    const doc = try sut.parseDocumentLeaky(arena.allocator(), input, .{});
    @memset(input, 'x');
    try std.testing.expectEqualStrings("2", doc.object.keys()[0]);
    try std.testing.expectEqualStrings("1", doc.object.keys()[1]);
    try std.testing.expectEqualStrings("9007199254740993", doc.object.get("2").?.number_string);
    try std.testing.expectEqualStrings("1e400", doc.object.get("1").?.number_string);
    try std.testing.expectEqualStrings("-0", doc.object.get("neg").?.number_string);
    try std.testing.expectEqualStrings("1e-9999", doc.object.get("tiny").?.number_string);
    try std.testing.expectEqualStrings("\xed\xb0\x80", doc.object.get("__proto__").?.object.get("\xed\xa0\x80").?.string);
    var binary = try sut.parseStrict(a, "[1e400,-0,9007199254740993]", .{});
    defer binary.deinit();
    try std.testing.expect(std.math.isInf(binary.value.array[0].number));
    try std.testing.expect(std.math.signbit(binary.value.array[1].number));
    try std.testing.expectEqual(@as(f64, 9007199254740992), binary.value.array[2].number);
}

test "H0 shared strict preflight and document parser agree on malformed inputs and budgets" {
    const invalid = [_][]const u8{ "", "[", "{\"x\":", "\"\\u", "\"\\u12x0\"", "01", "-", "1e+", "[true,]", "{\"x\":1,}", "NaN", "Infinity", "true false" };
    for (invalid) |input| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const expected = blk: {
            _ = sut.parseDocumentLeaky(arena.allocator(), input, .{}) catch |err| break :blk err;
            return error.ExpectedSyntaxFailure;
        };
        sut.validateStrict(input, .{}) catch |err| {
            try std.testing.expectEqual(expected, err);
            continue;
        };
        return error.ExpectedSyntaxFailure;
    }
    try sut.validateStrict("{\"\\ud800\":[1e400,\"\\udc00\"]}", .{});
    try std.testing.expectError(error.LimitExceeded, sut.validateStrict("[[0]]", .{ .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.validateStrict("[0,1]", .{ .max_nodes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.validateStrict("[0]", .{ .max_bytes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.validateStrict("[0]", .{ .max_work_bytes = 2 }));
    try std.testing.expectError(error.InvalidUtf8, sut.validateStrict("\"\xff\"", .{}));
    try std.testing.expectError(error.Syntax, sut.validateNumber("true"));
    try std.testing.expectError(error.Syntax, sut.validateNumber("1e+"));
    try sut.validateNumber("-0.000001e+9999");
}

test "H0 document projection releases partial ownership at every allocation failure" {
    try std.testing.checkAllAllocationFailures(a, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const doc = try sut.parseDocumentLeaky(arena.allocator(), "{\"x\":[\"\\ud800\",1e400,-0,9007199254740993],\"__proto__\":{\"k\":\"v\"}}", .{});
            try std.testing.expectEqualStrings("1e400", doc.object.get("x").?.array.items[1].number_string);
        }
    }.check, .{});
}

fn expectProjection(want: []const u8, got: []const u8) !void {
    const snapshot = try std.fmt.allocPrint(a, "[]const u8\n  \"{s}\"", .{want});
    defer a.free(snapshot);
    try oh.snap(@src(), snapshot).expectEqual(@as([]const u8, got));
}

test "CORE06 JSON seam strict parsing preserves UTF16 and rejects partial syntax" {
    for ([_][]const u8{ "", " \r\n", "{\"choices\":", "[1,", "\"abc", "tru", "1e+", "\"\\u12" }) |input|
        try std.testing.expectError(error.UnexpectedEndOfInput, sut.parseStrict(a, input, .{}));
    for ([_][]const u8{ "{\"x\":1,}", "[1,]", "\"a\\q\"", "\"a\nb\"", "true garbage", "01", "NaN", "Infinity", "\"\\uX\"", "\u{feff}{}" }) |input|
        try std.testing.expectError(error.Syntax, sut.parseStrict(a, input, .{}));
    var source = [_]u8{ '"', 'o', 'k', '"' };
    var owned = try sut.parseStrict(a, &source, .{});
    defer owned.deinit();
    @memset(&source, 'x');
    try std.testing.expect(owned.value == .string);
    try std.testing.expectEqualStrings("ok", owned.value.string);
    var p = try sut.parseStrict(a, "{\"\\ud800\":\"\\udc00\",\"\\ud83d\\ude42\":1,\"\xf0\x9f\x99\x82\":2,\"__proto__\":null}", .{});
    defer p.deinit();
    try std.testing.expect(p.value == .object);
    try std.testing.expectEqual(@as(usize, 3), p.value.object.keys().len);
    const low = p.value.object.get("\xed\xa0\x80") orelse return error.TestUnexpectedResult;
    try std.testing.expect(low == .string);
    try std.testing.expectEqualStrings("\xed\xb0\x80", low.string);
    const pair = p.value.object.get("\xf0\x9f\x99\x82") orelse return error.TestUnexpectedResult;
    try std.testing.expect(pair == .number);
    try std.testing.expectEqual(@as(f64, 2), pair.number);
    try std.testing.expect(p.value.object.get("__proto__") != null);
    var raw = try sut.parseStrict(a, "\"\xed\xa0\x80\\udc00\"", .{ .input_encoding = .wtf8 });
    defer raw.deinit();
    try std.testing.expectEqualStrings("\xf0\x90\x80\x80", raw.value.string);
    try std.testing.expectError(error.InvalidUtf8, sut.parseStrict(a, "\"\xed\xa0\x80\"", .{}));
}

test "CORE06 JSON seam clone owns values after source teardown" {
    var copy = blk: {
        var source = try sut.parseStreamingJson(a, "{\"k\":[\"\\ud800\",1e400,-1e400,-0,NaN],\"__proto__\":null,\"__proto__\":5,", .{});
        defer source.deinit();
        var cloned = try sut.clone(a, source.value, .{});
        errdefer cloned.deinit();
        try std.testing.expect(cloned.value == .object);
        try std.testing.expect(source.value.object.keys().ptr != cloned.value.object.keys().ptr);
        break :blk cloned;
    };
    defer copy.deinit();
    const list = copy.value.object.get("k") orelse return error.TestUnexpectedResult;
    try std.testing.expect(list == .array);
    try std.testing.expectEqual(@as(usize, 5), list.array.len);
    try std.testing.expectEqualStrings("\xed\xa0\x80", list.array[0].string);
    try std.testing.expect(std.math.isInf(list.array[1].number) and list.array[1].number > 0);
    try std.testing.expect(std.math.isInf(list.array[2].number) and list.array[2].number < 0);
    try std.testing.expect(list.array[3].number == 0 and std.math.signbit(list.array[3].number));
    try std.testing.expect(std.math.isNan(list.array[4].number));
    try std.testing.expect(!copy.value.object.inherits_proto_setter);
    try std.testing.expectEqual(@as(f64, 5), copy.value.object.get("__proto__").?.number);
    const projected = try sut.stringify(a, copy.value, .{});
    defer a.free(projected);
    try expectProjection("{\"k\":[\"\\ud800\",null,null,0,null],\"__proto__\":5}", projected);
    // Serialization must not mutate the lossless live number nodes.
    try std.testing.expect(std.math.isNan(list.array[4].number));
}

test "CORE06 JSON seam stringify JS index order escapes and number projection" {
    var p = try sut.parseStrict(a, "{\"b\":-0,\"4294967295\":1,\"01\":2,\"10\":3,\"0\":4,\"2\":5,\"4294967294\":6,\"__proto__\":7,\"s\":\"\\ud800\\u0041\\udc00\\ud83d\\ude42\\u0000\\b\\f\\n\\r\\t\\\"\\\\\"}", .{});
    defer p.deinit();
    const text = try sut.stringify(a, p.value, .{});
    defer a.free(text);
    try expectProjection("{\"0\":4,\"2\":5,\"10\":3,\"4294967294\":6,\"b\":0,\"4294967295\":1,\"01\":2,\"__proto__\":7,\"s\":\"\\ud800A\\udc00\xf0\x9f\x99\x82\\u0000\\b\\f\\n\\r\\t\\\"\\\\\"}", text);
    for ([_]Case{
        .{ .input = "null", .want = "null" },                                                                                .{ .input = "true", .want = "true" },
        .{ .input = "[1e400,-1e400,NaN,-0,1e-7,1e20,1e21]", .want = "[null,null,null,0,1e-7,100000000000000000000,1e+21]" },
    }) |v| {
        var parsed = try sut.parseStreamingJson(a, v.input, .{});
        defer parsed.deinit();
        const actual = try sut.stringify(a, parsed.value, .{});
        defer a.free(actual);
        try expectProjection(v.want, actual);
    }
}

test "CORE06 JSON seam value operations enforce bounds and encoding" {
    try std.testing.expectError(error.LimitExceeded, sut.parseStrict(a, "[[]]", .{ .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStrict(a, "[1,2]", .{ .max_nodes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStrict(a, "{}", .{ .max_bytes = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStrict(a, "{}", .{ .max_work_bytes = 1 }));
    const tree: sut.Value = .{ .array = &.{.{ .array = &.{.{ .string = "abc" }} }} };
    try std.testing.expectError(error.LimitExceeded, sut.clone(a, tree, .{ .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.clone(a, tree, .{ .max_nodes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.clone(a, tree, .{ .max_bytes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.clone(a, tree, .{ .max_work_bytes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.stringify(a, tree, .{ .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.stringify(a, tree, .{ .max_nodes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.stringify(a, tree, .{ .max_bytes = 8 }));
    try std.testing.expectError(error.LimitExceeded, sut.stringify(a, tree, .{ .max_work_bytes = 2 }));
    const exact = try sut.stringify(a, tree, .{ .max_bytes = 9 });
    defer a.free(exact);
    try expectProjection("[[\"abc\"]]", exact);
    for ([_][]const u8{ "\xff", "\xc0\x80", "\xed\xa0\x00", "\xf0\x9f" }) |bad| {
        const value: sut.Value = .{ .string = bad };
        try std.testing.expectError(error.InvalidUtf8, sut.clone(a, value, .{}));
        try std.testing.expectError(error.InvalidUtf8, sut.stringify(a, value, .{}));
    }
    // Cycles are outside the JSON value model, but still hit the depth bound.
    var cycle: [1]sut.Value = undefined;
    cycle[0] = .{ .array = &cycle };
    try std.testing.expectError(error.LimitExceeded, sut.clone(a, cycle[0], .{}));
    try std.testing.expectError(error.LimitExceeded, sut.stringify(a, cycle[0], .{}));
}

fn seamAllocationPaths(alloc: std.mem.Allocator) !void {
    var strict = try sut.parseStrict(alloc, "{\"k\":[\"\\ud800\",1e400,-0],\"2\":true,\"1\":null}", .{});
    defer strict.deinit();
    var copy = try sut.clone(alloc, strict.value, .{});
    defer copy.deinit();
    const text = try sut.stringify(alloc, copy.value, .{});
    defer alloc.free(text);
    for ([_][]const u8{ "{\"long\":[\"allocated\",", "{\"s\":\"prefix\\q\"}" }) |bad| {
        if (sut.parseStrict(alloc, bad, .{})) |unexpected| {
            var parsed = unexpected;
            parsed.deinit();
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.Syntax, error.UnexpectedEndOfInput => {},
            else => return err,
        }
    }
}

test "CORE06 JSON seam all allocation failures propagate and release ownership" {
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), seamAllocationPaths, .{});
}

fn render(w: *std.Io.Writer, v: sut.Value) anyerror!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .number => |n| if (std.math.isNan(n)) {
            try w.writeAll("NaN");
        } else if (n == 0 and std.math.signbit(n)) {
            try w.writeAll("-0");
        } else try jstext.writeNumber(w, n),
        .string => |s| try json.writeJsonStr(w, s),
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try render(w, item);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            try w.writeByte('{');
            for (obj.keys(), obj.values(), 0..) |key, value, i| {
                if (i != 0) try w.writeByte(',');
                try json.writeJsonStr(w, key);
                try w.writeByte(':');
                try render(w, value);
            }
            try w.writeByte('}');
        },
    }
}

const oracle_reference = @embedFile("pi_stream_json_reference.json");
const oracle_provenance = @embedFile("pi_stream_json_reference.json.provenance.json");

fn expectHash(text: []const u8, want: []const u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(want, &hex);
}

// Lossless fixture transport. This is not JSON.stringify(input) or replacement
// decoding: raw lone UTF-16 surrogates must reach the public helper unchanged.
fn fixtureInput(alloc: std.mem.Allocator, typed: std.json.Value) ![]const u8 {
    try std.testing.expectEqualStrings("string", typed.object.get("type").?.string);
    const units = typed.object.get("units").?.array.items;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        const unit: u16 = std.math.cast(u16, units[i].integer) orelse return error.InvalidFixture;
        var cp: u21 = unit;
        if (unit >= 0xd800 and unit <= 0xdbff and i + 1 < units.len) {
            const low: u16 = std.math.cast(u16, units[i + 1].integer) orelse return error.InvalidFixture;
            if (low >= 0xdc00 and low <= 0xdfff) {
                cp = 0x10000 + (cp - 0xd800) * 1024 + (@as(u21, low) - 0xdc00);
                i += 1;
            }
        }
        if (cp >= 0xd800 and cp <= 0xdfff) {
            try out.appendSlice(alloc, &.{ @as(u8, 0xe0) | @as(u8, @intCast(cp >> 12)), @as(u8, 0x80) | @as(u8, @intCast((cp >> 6) & 63)), @as(u8, 0x80) | @as(u8, @intCast(cp & 63)) });
        } else {
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(cp, &buf);
            try out.appendSlice(alloc, buf[0..n]);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn utf16Units(alloc: std.mem.Allocator, text: []const u8) ![]const u16 {
    var units: std.ArrayList(u16) = .empty;
    errdefer units.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        const n = try std.unicode.utf8ByteSequenceLength(text[i]);
        if (n > text.len - i) return error.InvalidCodecString;
        const slice = text[i..][0..n];
        const cp: u21 = if (n == 3 and slice[0] == 0xed and slice[1] >= 0xa0 and slice[1] <= 0xbf and slice[2] >= 0x80 and slice[2] <= 0xbf)
            0xd000 + (@as(u21, slice[1] & 63) << 6) + (slice[2] & 63)
        else
            try std.unicode.utf8Decode(slice);
        if (cp > 0xffff) {
            try units.append(alloc, @intCast(0xd800 + ((cp - 0x10000) >> 10)));
            try units.append(alloc, @intCast(0xdc00 + ((cp - 0x10000) & 1023)));
        } else try units.append(alloc, @intCast(cp));
        i += n;
    }
    return units.toOwnedSlice(alloc);
}

fn typedString(alloc: std.mem.Allocator, w: *std.Io.Writer, text: []const u8) !void {
    try w.writeAll("{\"type\":\"string\",\"units\":[");
    const units = try utf16Units(alloc, text);
    defer alloc.free(units);
    for (units, 0..) |unit, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{d}", .{unit});
    }
    try w.writeAll("]}");
}

fn typedValue(alloc: std.mem.Allocator, w: *std.Io.Writer, value: sut.Value) anyerror!void {
    switch (value) {
        .null => try w.writeAll("{\"type\":\"null\"}"),
        .bool => |b| try w.print("{{\"type\":\"boolean\",\"value\":{s}}}", .{if (b) "true" else "false"}),
        .number => |n| {
            try w.writeAll("{\"type\":\"number\",\"value\":\"");
            if (std.math.isNan(n)) {
                try w.writeAll("NaN");
            } else if (n == 0 and std.math.signbit(n)) {
                try w.writeAll("-0");
            } else try jstext.writeNumber(w, n);
            try w.writeAll("\"}");
        },
        .string => |s| try typedString(alloc, w, s),
        .array => |items| {
            try w.writeAll("{\"type\":\"array\",\"items\":[");
            for (items, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try typedValue(alloc, w, item);
            }
            try w.writeAll("]}");
        },
        .object => |object| {
            const Entry = struct {
                key: []const u8,
                units: []const u16,
                value: sut.Value,
                fn less(_: void, lhs: @This(), rhs: @This()) bool {
                    return std.mem.order(u16, lhs.units, rhs.units) == .lt;
                }
            };
            const entries = try alloc.alloc(Entry, object.keys().len);
            defer alloc.free(entries);
            var initialized: usize = 0;
            defer for (entries[0..initialized]) |entry| alloc.free(entry.units);
            for (object.keys(), object.values(), entries) |key, v, *entry| {
                entry.* = .{ .key = key, .units = try utf16Units(alloc, key), .value = v };
                initialized += 1;
            }
            std.mem.sort(Entry, entries, {}, Entry.less);
            try w.writeAll("{\"type\":\"object\",\"entries\":[");
            for (entries, 0..) |entry, i| {
                if (i != 0) try w.writeByte(',');
                try w.writeByte('[');
                try typedString(alloc, w, entry.key);
                try w.writeByte(',');
                try typedValue(alloc, w, entry.value);
                try w.writeByte(']');
            }
            try w.writeAll("]}");
        },
    }
}

// Every one of the 103 fixture inputs uses the same lossless UTF-16 carrier;
// there is no case-specific rewriting, escaping, replacement or exemption.
const oracle_limits: sut.Limits = .{ .input_encoding = .wtf8 };
const OracleCall = enum { parseStreamingJson, repairJson };
fn observedCall(alloc: std.mem.Allocator, input: []const u8, call: OracleCall) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    var result: sut.Value = undefined;
    var parsed: ?sut.Parsed = null;
    defer if (parsed) |*p| p.deinit();
    var repaired: ?[]u8 = null;
    defer if (repaired) |r| a.free(r);
    var failure: ?sut.Error = null;
    switch (call) {
        .parseStreamingJson => {
            parsed = sut.parseStreamingJson(a, input, oracle_limits) catch |err| blk: {
                failure = err;
                break :blk null;
            };
            if (parsed) |p| result = p.value;
        },
        .repairJson => {
            repaired = sut.repairJson(a, input, oracle_limits) catch |err| blk: {
                failure = err;
                break :blk null;
            };
            if (repaired) |r| result = .{ .string = r };
        },
    }
    if (failure) |err| {
        // Host errors have no JS Error name/message pair. Preserve their named
        // identity in both fields, never pretend they are a Pi SyntaxError.
        try output.writer.writeAll("{\"threw\":{\"name\":");
        try typedString(alloc, &output.writer, @errorName(err));
        try output.writer.writeAll(",\"message\":");
        try typedString(alloc, &output.writer, @errorName(err));
        try output.writer.writeAll("}}");
    } else {
        try output.writer.writeAll("{\"returned\":");
        try typedValue(alloc, &output.writer, result);
        try output.writer.writeByte('}');
    }
    return alloc.dupe(u8, output.written());
}

fn observationMatches(expected: []const u8, actual: []const u8) bool {
    return std.mem.eql(u8, expected, actual);
}

test "CORE06 JSON F-JSON pinned 103 cases both public calls typed replay" {
    try expectHash(oracle_reference, "3ebe02de4530df189ab4ad81cfc11eea6b421ada95032187ebc453997f7a349f");
    try expectHash(oracle_provenance, "c01fa12fb047636172506b04f1647ee70f9e5a9ad238d569d3897c11c0b0f556");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fixture = try std.json.parseFromSlice(std.json.Value, alloc, oracle_reference, .{});
    defer fixture.deinit();
    try std.testing.expectEqualStrings("core06-f-json-typed-v1", fixture.value.object.get("schema").?.string);
    const provenance = try std.json.parseFromSlice(std.json.Value, alloc, oracle_provenance, .{});
    defer provenance.deinit();
    try std.testing.expectEqual(@as(i64, 103), provenance.value.object.get("caseCount").?.integer);
    const executed = provenance.value.object.get("executed").?.object;
    try std.testing.expectEqual(@as(i64, 103), executed.get("parseStreamingJson").?.integer);
    try std.testing.expectEqual(@as(i64, 103), executed.get("repairJson").?.integer);
    const vectors = fixture.value.object.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 103), vectors.len);
    var mismatches: usize = 0;
    var public_calls: usize = 0;
    for (vectors) |vector| {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const s = scratch.allocator();
        const v = vector.object;
        const input = try fixtureInput(s, v.get("input").?);
        inline for (std.meta.tags(OracleCall)) |call| {
            const expected = try std.json.Stringify.valueAlloc(s, v.get(@tagName(call)).?, .{});
            const actual = try observedCall(s, input, call);
            public_calls += 1;
            if (!observationMatches(expected, actual)) {
                mismatches += 1;
                std.debug.print("F-JSON mismatch {s} {s}\n", .{ v.get("id").?.string, @tagName(call) });
                const snap = try std.fmt.allocPrint(s, "[]const u8\n  \"{s}\"", .{expected});
                oh.snap(@src(), snap).expectEqual(actual) catch |err| switch (err) {
                    error.TestUnexpectedResult => {}, // Count all cases; assert zero below.
                    else => return err,
                };
            }
        }
        // partialParseDiagnostic is deliberately NOT a public-call expectation.
    }
    std.debug.print("F-JSON cases={d} public_calls={d} mismatches={d}\n", .{ vectors.len, public_calls, mismatches });
    const summary = try std.fmt.allocPrint(alloc, "cases={d};public_calls={d};mismatches={d}", .{ vectors.len, public_calls, mismatches });
    try oh.snap(@src(),
        \\[]const u8
        \\  "cases=103;public_calls=206;mismatches=0"
    ).expectEqual(@as([]const u8, summary));
}

test "CORE06 JSON F-JSON codec UTF16 ordering and real fixture negative control" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fixture = try std.json.parseFromSlice(std.json.Value, alloc, oracle_reference, .{});
    defer fixture.deinit();
    const first = fixture.value.object.get("cases").?.array.items[0];
    const input = try fixtureInput(alloc, first.object.get("input").?);
    const expected_value = first.object.get("parseStreamingJson").?;
    const expected = try std.json.Stringify.valueAlloc(alloc, expected_value, .{});
    const actual = try observedCall(alloc, input, .parseStreamingJson);
    try std.testing.expect(observationMatches(expected, actual));
    // Mutate a real recorded observation; the same replay comparator must reject it.
    var returned = expected_value.object.get("returned").?.object;
    try returned.put(alloc, "type", .{ .string = "undefined" });
    const mutated = try std.json.Stringify.valueAlloc(alloc, expected_value, .{});
    try std.testing.expect(!observationMatches(mutated, actual));
    var object: sut.Object = .{};
    try object.properties.put(alloc, "\u{e000}", .{ .number = -0.0 });
    try object.properties.put(alloc, "😀", .{ .number = std.math.nan(f64) });
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try typedValue(alloc, &out.writer, .{ .object = object });
    try oh.snap(@src(),
        \\[]const u8
        \\  "{"type":"object","entries":[[{"type":"string","units":[55357,56832]},{"type":"number","value":"NaN"}],[{"type":"string","units":[57344]},{"type":"number","value":"-0"}]]}"
    ).expectEqual(@as([]const u8, out.written()));
    const units = try utf16Units(alloc, "\xed\xa0\x80\xed\xb0\x80\xef\xbf\xbd");
    try std.testing.expectEqualSlices(u16, &.{ 0xd800, 0xdc00, 0xfffd }, units);
}

const Case = struct { input: []const u8, want: []const u8 };
fn cases(vectors: []const Case) !void {
    for (vectors, 0..) |v, i| {
        errdefer std.debug.print("source vector {d}: {s}\n", .{ i, v.input });
        var parsed = try sut.parseStreamingJson(a, v.input, .{});
        defer parsed.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try render(&out.writer, parsed.value);
        // Input plus full typed value projection: no field is selected away.
        const got = try std.fmt.allocPrint(a, "case={d};value={s}", .{ i, out.written() });
        defer a.free(got);
        const snapshot = try std.fmt.allocPrint(a, "[]const u8\n  \"case={d};value={s}\"", .{ i, v.want });
        defer a.free(snapshot);
        try oh.snap(@src(), snapshot).expectEqual(@as([]const u8, got));
    }
}

test "CORE06 JSON strict repair and partial source vectors" {
    try cases(&.{
        .{ .input = "", .want = "{}" },
        .{ .input = " \t\n", .want = "{}" },
        .{ .input = "\u{feff}\u{a0}", .want = "{}" },
        .{ .input = "null", .want = "null" },
        .{ .input = "n", .want = "{}" },
        .{ .input = "true", .want = "true" },
        .{ .input = "t", .want = "true" },
        .{ .input = "fal", .want = "false" },
        .{ .input = "true garbage", .want = "true" },
        .{ .input = "{}garbage", .want = "{}" },
        .{ .input = "[null,n,t,f]", .want = "[null]" },
        .{ .input = "[1, true, n", .want = "[1,true,null]" },
        .{ .input = "{\"x\":n", .want = "{\"x\":null}" },
        .{ .input = "{\"x\":1,\"y\":", .want = "{\"x\":1}" },
        .{ .input = "{\"x\"", .want = "{}" },
        .{ .input = "{\"x\":{\"y\":[1,\"abc", .want = "{\"x\":{\"y\":[1,\"abc\"]}}" },
        .{ .input = "[1,2,]", .want = "[1,2]" },
        .{ .input = "{\"a\":1,}", .want = "{\"a\":1}" },
        .{ .input = "[\"a\"\"b\"]", .want = "[\"a\",\"b\"]" },
        .{ .input = "{\"a\":true \"b\":2}", .want = "{\"a\":true,\"b\":2}" },
        .{ .input = "{\"a\"X1}", .want = "{\"a\":1}" },
        .{ .input = "[1 2]", .want = "[]" },
        .{ .input = "[1,,2]", .want = "[1]" },
        .{ .input = "\"abc", .want = "\"abc\"" },
        .{ .input = "\"abc\\", .want = "\"abc\"" },
        .{ .input = "\"abc\\q", .want = "\"abc\"" },
        .{ .input = "\"abc\\q\"", .want = "\"abc\\\\q\"" },
        .{ .input = "\"abc\\u12", .want = "\"abc\"" },
        .{ .input = "\"abc\\u12\"", .want = "{}" },
        .{ .input = "\"abc\\u0041", .want = "\"abcA\"" },
        .{ .input = "\"a\nb", .want = "\"a\\nb\"" },
        .{ .input = "\"a\\q\\u12", .want = "\"a\\\\q\"" },
        .{ .input = "{\"x\":\"a\nb\"}", .want = "{\"x\":\"a\\nb\"}" },
        .{ .input = "[\"a\nb\"]", .want = "[\"a\\nb\"]" },
        .{ .input = "[\"a\nb\",", .want = "[]" },
        .{ .input = "-", .want = "{}" },
        .{ .input = "1e", .want = "1" },
        .{ .input = "1e+", .want = "1" },
        .{ .input = "1E+", .want = "{}" },
        .{ .input = "1.", .want = "{}" },
        .{ .input = "01", .want = "{}" },
        .{ .input = "[1e,2]", .want = "[1,2]" },
        .{ .input = "[1E,2]", .want = "[]" },
        .{ .input = "[1.,2]", .want = "[]" },
        .{ .input = "[1e,2e", .want = "[]" },
        .{ .input = "{\"x\":1e,\"e\":2}", .want = "{}" },
        .{ .input = "Infinity", .want = "Infinity" },
        .{ .input = "I", .want = "Infinity" },
        .{ .input = "-I", .want = "-Infinity" },
        .{ .input = "N", .want = "NaN" },
        .{ .input = "1e400", .want = "Infinity" },
        .{ .input = "-1e-400", .want = "-0" },
        .{ .input = "9007199254740993", .want = "9007199254740992" },
        .{ .input = "{\"x\":1,\"x\":2}", .want = "{\"x\":2}" },
        .{ .input = "{\"__proto__\":1}", .want = "{\"__proto__\":1}" },
        .{ .input = "{\"__proto__\":1,", .want = "{}" },
        .{ .input = "\u{feff} 1 ", .want = "1" },
        .{ .input = "[\u{a0}1]", .want = "[]" },
        .{ .input = "[\"é🙂\",{\"猫\":true}]", .want = "[\"é🙂\",{\"猫\":true}]" },
        .{ .input = "{", .want = "{}" },
        .{ .input = "[", .want = "[]" },
    });
}

test "CORE06 JSON source prototype assignment and escape parity" {
    try cases(&.{
        .{ .input = "{\"__proto__\":null,\"__proto__\":5,", .want = "{\"__proto__\":5}" },
        .{ .input = "{\"__proto__\":{\"__proto__\":null},\"__proto__\":5,", .want = "{\"__proto__\":5}" },
        .{ .input = "{\"__proto__\":[],\"x\":1,", .want = "{\"x\":1}" },
        .{ .input = "\"abc\\\\", .want = "\"abc\\\\\"" },
        .{ .input = "\"abc\\\\\\", .want = "\"abc\\\\\"" },
        .{ .input = "\"x\"junk", .want = "\"x\"" },
        .{ .input = "\"x\\\"y", .want = "\"x\\\"y\"" },
        .{ .input = "{\"a\":0,\"b\":\"x\\u1", .want = "{\"a\":0,\"b\":\"x\"}" },
        .{ .input = "[0,1e]", .want = "[0,1]" },
        .{ .input = "[null,tru", .want = "[null,true]" },
        .{ .input = "[null,tru ]", .want = "[null]" },
        .{ .input = "[truefalse]", .want = "[true,false]" },
        .{ .input = "{\"a\":-}", .want = "{}" },
        .{ .input = "{\"a\"é1}", .want = "{\"a\":1}" },
        .{ .input = "{\"a\"猫true}", .want = "{\"a\":true}" },
        .{ .input = "{\"a\"🙂1}", .want = "{}" },
        .{ .input = "[{\"a\"🙂1,2]", .want = "[{},2]" },
        .{ .input = "{\"x\":{\"a\"🙂1,\"y\":2}", .want = "{\"x\":{},\"y\":2}" },
        .{ .input = "[\"a\\q\",2]", .want = "[\"a\\\\q\",2]" },
        .{ .input = "[\"a\\q\",", .want = "[]" },
    });
}

test "CORE06 JSON repair exact escape control and quote state" {
    const input = "outside\\q\n\"a\\q\\u12\\u0041\\\"\x00\x08\x0c\n\r\t\x1f\" tail\\";
    const repaired = try sut.repairJson(a, input, .{});
    defer a.free(repaired);
    try oh.snap(@src(),
        \\[]const u8
        \\  "outside\q
        \\"a\\q\u12\u0041\"\u0000\b\f\n\r\t\u001f" tail\"
    ).expectEqual(@as([]const u8, repaired));
    const terminal = try sut.repairJson(a, "\"abc\\", .{});
    defer a.free(terminal);
    try std.testing.expectEqualStrings("\"abc\\\\", terminal);
    const again = try sut.repairJson(a, repaired, .{});
    defer a.free(again);
    try std.testing.expectEqualStrings(repaired, again);
    for (0..32) |control| {
        const raw = [_]u8{ '"', @intCast(control), '"' };
        var p = try sut.parseStreamingJson(a, &raw, .{});
        defer p.deinit();
        try std.testing.expect(p.value == .string);
        try std.testing.expectEqualSlices(u8, raw[1..2], p.value.string);
    }
}

test "CORE06 JSON UTF8 ownership and UTF16 escape values" {
    var input = [_]u8{ '"', 'h', 'i', '"' };
    var owned = try sut.parseStreamingJson(a, &input, .{});
    defer owned.deinit();
    @memset(&input, 'x');
    try std.testing.expect(owned.value == .string);
    try std.testing.expectEqualStrings("hi", owned.value.string);
    for ([_][]const u8{ "\xff", "\"\xc0\x80\"", "\"\xed\xa0\x80\"", "\"\xf0\x9f" }) |bad| {
        try std.testing.expectError(error.InvalidUtf8, sut.parseStreamingJson(a, bad, .{}));
        try std.testing.expectError(error.InvalidUtf8, sut.repairJson(a, bad, .{}));
    }
    const Escape = struct { text: []const u8, bytes: []const u8 };
    for ([_]Escape{
        .{ .text = "\"\\ud83d\\ude42\"", .bytes = "🙂" },
        .{ .text = "\"\\ud800\"", .bytes = "\xed\xa0\x80" },
        .{ .text = "\"\\udc00\"", .bytes = "\xed\xb0\x80" },
        .{ .text = "\"\\ud800\\u0041\"", .bytes = "\xed\xa0\x80A" },
    }) |v| {
        var p = try sut.parseStreamingJson(a, v.text, .{});
        defer p.deinit();
        try std.testing.expect(p.value == .string);
        try std.testing.expectEqualStrings(v.bytes, p.value.string);
    }
}

test "CORE06 JSON lossless UTF16 carrier validation canonical keys and boundaries" {
    // Source-derived additions: escaped/raw pairs are the same JS UTF-16 key.
    for ([_][]const u8{
        "\"\xed\xa0\x80\\udc00\"",
        "\"\\ud800\xed\xb0\x80\"",
        "\"\xed\xa0\x80\xed\xb0\x80\"",
    }) |input| {
        var p = try sut.parseStreamingJson(a, input, oracle_limits);
        defer p.deinit();
        try std.testing.expect(p.value == .string);
        try std.testing.expectEqualStrings("\xf0\x90\x80\x80", p.value.string);
        const repaired = try sut.repairJson(a, input, oracle_limits);
        defer a.free(repaired);
        try std.testing.expectEqualStrings(input, repaired);
    }
    var p = try sut.parseStreamingJson(a, "{\"\xed\xa0\x80\\udc00\":1,\"\xf0\x90\x80\x80\":2}", oracle_limits);
    defer p.deinit();
    try std.testing.expect(p.value == .object);
    try std.testing.expectEqual(@as(usize, 1), p.value.object.keys().len);
    const value = p.value.object.get("\xf0\x90\x80\x80") orelse return error.TestUnexpectedResult;
    try std.testing.expect(value == .number);
    try std.testing.expectEqual(@as(f64, 2), value.number);
    for ([_][]const u8{ "\xff", "\"\xc0\x80\"", "\"\xed\xa0\x00\"", "\"\xf0\x9f" }) |bad| {
        try std.testing.expectError(error.InvalidUtf8, sut.parseStreamingJson(a, bad, oracle_limits));
        try std.testing.expectError(error.InvalidUtf8, sut.repairJson(a, bad, oracle_limits));
    }
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "[[]]", .{ .input_encoding = .wtf8, .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "[1,2]", .{ .input_encoding = .wtf8, .max_nodes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "\"\xed\xa0\x80\"", .{ .input_encoding = .wtf8, .max_bytes = 4 }));
    try std.testing.expectError(error.LimitExceeded, sut.repairJson(a, "\"\xed\xa0\x80\"", .{ .input_encoding = .wtf8, .max_bytes = 4 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "{}", .{ .input_encoding = .wtf8, .max_work_bytes = 1 }));
}

fn wtf8AllocationPaths(alloc: std.mem.Allocator) !void {
    for ([_][]const u8{
        "{\"\xed\xa0\x80\":\"\xed\xb0\x80\"}",
        "{\"\xed\xa0\x80\\udc00\":1,\"\xf0\x90\x80\x80\":2}",
        "[\"\xed\xa0\x80\n\\q\"]",
        "{\"x\":\"\xed\xa0\x80\\udc00\\u12",
    }) |input| {
        var p = try sut.parseStreamingJson(alloc, input, oracle_limits);
        p.deinit();
        const repaired = try sut.repairJson(alloc, input, oracle_limits);
        alloc.free(repaired);
    }
}

fn allocationPaths(alloc: std.mem.Allocator) !void {
    for ([_][]const u8{ "{\"s\":\"hello\",\"a\":[1,true,null]}", "{\"s\":\"a\nb\"}", "{\"a\":[1,\"abc\\u12", "[\"a\nb\",", "garbage", "\"a\\q\\u12", "{\"__proto__\":null,\"__proto__\":5," }) |input| {
        var p = try sut.parseStreamingJson(alloc, input, .{});
        p.deinit();
        const r = try sut.repairJson(alloc, input, .{});
        alloc.free(r);
    }
}

test "CORE06 JSON allocation failures and hard limits propagate" {
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), allocationPaths, .{});
    try std.testing.checkAllAllocationFailures(backing.allocator(), wtf8AllocationPaths, .{});
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "[[]]", .{ .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "[[],", .{ .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "[1,2]", .{ .max_nodes = 2 }));
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "xxxx", .{ .max_bytes = 3 }));
    try std.testing.expectError(error.LimitExceeded, sut.repairJson(a, "xxxx", .{ .max_bytes = 3 }));
    var p = try sut.parseStreamingJson(a, "[1]", .{ .max_depth = 1, .max_nodes = 2, .max_bytes = 3 });
    defer p.deinit();
    try std.testing.expect(p.value == .array);
    var deep: [258]u8 = undefined;
    @memset(deep[0..129], '[');
    @memset(deep[129..], ']');
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, &deep, .{ .max_depth = 10000 }));
}

test "CORE06 JSON global number fallback has a cumulative work bound" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(a);
    try input.appendSlice(a, "[\"");
    try input.appendNTimes(a, 'A', 256);
    try input.appendSlice(a, "\",");
    for (0..4) |_| try input.appendSlice(a, "[1.,");
    // PJ's global lastIndexOf('e') is -1: substring swaps start with zero,
    // reparsing the large preceding string each time, without deep recursion.
    if (sut.parseStreamingJson(a, input.items, .{ .max_work_bytes = 2000 })) |result| {
        var unexpected = result;
        unexpected.deinit();
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.LimitExceeded, err);
    try std.testing.expectError(error.LimitExceeded, sut.parseStreamingJson(a, "{}", .{ .max_work_bytes = 1 }));
    // Validation, trimming and the strict attempt each charge two bytes.
    var exact = try sut.parseStreamingJson(a, "{}", .{ .max_work_bytes = 6 });
    defer exact.deinit();
    try std.testing.expect(exact.value == .object);
}

test "CORE06 JSON bounded crap and mutate prefixes" {
    const seed = "{\"tool\":{\"a\":[1,true,\"x\\u1234\"],\"b\":null}}";
    for (0..seed.len + 1) |end| {
        var p = try sut.parseStreamingJson(a, seed[0..end], .{});
        p.deinit();
    }
    for (0..32) |salt| {
        var garbage: [32]u8 = undefined;
        for (&garbage, 0..) |*byte, i| byte.* = @intCast((i * 37 + salt * 17) % 256);
        var p = sut.parseStreamingJson(a, &garbage, .{}) catch |err| switch (err) {
            error.InvalidUtf8 => continue,
            else => return err,
        };
        p.deinit();
    }
    for (0..seed.len) |i| {
        var mutated: [seed.len]u8 = seed.*;
        mutated[i] = @intCast((i * 37) % 256);
        var p = sut.parseStreamingJson(a, &mutated, .{}) catch |err| switch (err) {
            error.InvalidUtf8 => continue,
            else => return err,
        };
        p.deinit();
    }
}
