//! P12 JSJSON behavioral tests. The parent owns compilation and RED/GREEN runs.
//! Oracle replay is added once the producer freezes its count and digest.
const std = @import("std");
const js = @import("jsjson.zig");
const oh = @import("ohsnap"){};
const alloc = std.testing.allocator;

fn roundTrip(body: []const u8) ![]u8 {
    var parsed = try js.parse(alloc, body);
    defer parsed.deinit();
    return js.stringify(alloc, parsed.value);
}

fn number(value: ?js.Value) !f64 {
    return switch (value orelse return error.TestUnexpectedResult) {
        .number => |n| n,
        else => error.TestUnexpectedResult,
    };
}

test "P12 JSJSON numbers are JS f64 including overflow underflow and negative zero" {
    const out = try roundTrip("[9007199254740993,-0,1e400,-1e400,1e-400,1e-7,1e-6,1e20,1e21]");
    defer alloc.free(out);
    try oh.snap(@src(),
        \\[]u8
        \\  "[9007199254740992,0,null,null,0,1e-7,0.000001,100000000000000000000,1e+21]"
    ).expectEqual(out);
    var parsed = try js.parse(alloc, "-0");
    defer parsed.deinit();
    try std.testing.expect(std.math.signbit(try number(parsed.value)));
}

test "P12 JSJSON object index ordering and duplicate last value first position" {
    const out = try roundTrip(
        "{\"z\":0,\"10\":10,\"2\":2,\"a\":1,\"z\":9,\"01\":3,\"4294967295\":5,\"4294967294\":4,\"__proto__\":7}",
    );
    defer alloc.free(out);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"2":2,"10":10,"4294967294":4,"z":9,"a":1,"01":3,"4294967295":5,"__proto__":7}"
    ).expectEqual(out);
}

test "P12 JSJSON escaped lone surrogates survive as WTF-8 and stringify escapes" {
    var parsed = try js.parse(alloc, "\"\\ud800X\\udc00\\ud83d\\ude00\"");
    defer parsed.deinit();
    const text = try js.toStr(alloc, parsed.value);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("\xed\xa0\x80X\xed\xb0\x80\xf0\x9f\x98\x80", text);
    const out = try js.stringify(alloc, parsed.value);
    defer alloc.free(out);
    try oh.snap(@src(),
        \\[]u8
        \\  ""\ud800X\udc00😀""
    ).expectEqual(out);
}

test "P12 JSJSON raw body matches Node Response BOM handling and maximal subparts" {
    const Case = struct { raw: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .raw = "\xef\xbb\xbf\"ok\"", .want = "ok" },
        .{ .raw = "\xef\xbb\xbf\xef\xbb\xbf\"ok\"", .want = "ok" },
        .{ .raw = "\"\xe2\x82\"", .want = "\u{fffd}" },
        .{ .raw = "\"\xf0\x9f\x98\"", .want = "\u{fffd}" },
        .{ .raw = "\"\xed\xa0\x80\"", .want = "\u{fffd}\u{fffd}\u{fffd}" },
        .{ .raw = "\"\xf4\x90\x80\x80\"", .want = "\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
        .{ .raw = "\"\xc0\x80\"", .want = "\u{fffd}\u{fffd}" },
        .{ .raw = "\"a\xc3(b\"", .want = "a\u{fffd}(b" },
        .{ .raw = "\"\xef\xbb\xbf\"", .want = "\u{feff}" },
    }) |case| {
        var parsed = try js.parse(alloc, case.raw);
        defer parsed.deinit();
        const out = try js.toStr(alloc, parsed.value);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
    try std.testing.expectError(error.InvalidJson, js.parse(alloc, "\xef\xbb\xbf\xef\xbb\xbf\xef\xbb\xbfnull"));
}

test "P12 JSJSON prop distinguishes missing null arrays and primitive values" {
    var parsed = try js.parse(alloc, "{\"n\":null,\"a\":[10,20],\"length\":3,\"__proto__\":42}");
    defer parsed.deinit();
    const a = js.prop(parsed.value, "a");
    const summary = try std.fmt.allocPrint(alloc,
        "missing={}\nnull={}\nindex={d}\nleading_zero={}\nnegative={}\nlength={d}\nproto={d}\nprimitive={}",
        .{
            js.prop(parsed.value, "missing") == null,
            js.nullish(js.prop(parsed.value, "n")),
            try number(js.prop(a, "1")),
            js.prop(a, "01") == null,
            js.prop(a, "-1") == null,
            try number(js.prop(a, "length")),
            try number(js.prop(parsed.value, "__proto__")),
            js.prop(.{ .string = "abc" }, "length") == null,
        },
    );
    defer alloc.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "missing=true
        \\null=true
        \\index=20
        \\leading_zero=true
        \\negative=true
        \\length=2
        \\proto=42
        \\primitive=true"
    ).expectEqual(summary);
}

test "P12 JSJSON truthiness and nullish checks follow JS not container emptiness" {
    const empty_array: js.Value = .{ .array = &.{} };
    const empty_object: js.Value = .{ .object = &.{} };
    const summary = try std.fmt.allocPrint(alloc,
        "array={}\nobject={}\nempty_string={}\nzero={}\nnan={}\nnull={}\nmissing={}\nfalse_nullish={}\nnull_nullish={}",
        .{
            js.truthy(empty_array), js.truthy(empty_object), js.truthy(.{ .string = "" }),
            js.truthy(.{ .number = -0.0 }), js.truthy(.{ .number = std.math.nan(f64) }),
            js.truthy(.null), js.truthy(null), js.nullish(.{ .bool = false }), js.nullish(.null),
        },
    );
    defer alloc.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "array=true
        \\object=true
        \\empty_string=false
        \\zero=false
        \\nan=false
        \\null=false
        \\missing=false
        \\false_nullish=false
        \\null_nullish=true"
    ).expectEqual(summary);
}

test "P12 JSJSON String coercion joins arrays recursively and preserves null distinction" {
    var parsed = try js.parse(alloc, "[null,true,[1,null,2],{},[],\"x\",1e400]");
    defer parsed.deinit();
    const out = try js.toStr(alloc, parsed.value);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(",true,1,,2,[object Object],,x,Infinity", out);
    const missing = try js.toStr(alloc, null);
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("undefined", missing);
    const nil = try js.toStr(alloc, .null);
    defer alloc.free(nil);
    try std.testing.expectEqualStrings("null", nil);
}

test "P12 JSJSON ordinary objects and valueOf shadows keep default primitive conversion" {
    for ([_][]const u8{
        "{}",
        "{\"valueOf\":null}",
        "{\"valueOf\":false}",
        "{\"valueOf\":0}",
        "{\"valueOf\":\"not callable\"}",
        "{\"valueOf\":[]}",
        "{\"valueOf\":{}}",
        "{\"tostring\":null}",
        "{\"child\":{\"toString\":null}}",
    }) |body| {
        var parsed = try js.parse(alloc, body);
        defer parsed.deinit();
        const text = try js.toStr(alloc, parsed.value);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("[object Object]", text);
        try std.testing.expect(std.math.isNan(try js.toNumber(parsed.value)));
    }
}

fn expectStringPrimitiveError(body: []const u8) !void {
    var parsed = try js.parse(alloc, body);
    defer parsed.deinit();
    const actual = js.toStr(alloc, parsed.value);
    // Free an unexpected success too, so the coordinated RED is not a leak.
    defer if (actual) |text| alloc.free(text) else |_| {};
    try std.testing.expectError(error.CannotConvertToPrimitive, actual);
}

test "P12 JSJSON String rejects every non-callable own toString" {
    for ([_][]const u8{
        "{\"toString\":null}",
        "{\"toString\":false}",
        "{\"toString\":0}",
        "{\"toString\":\"not callable\"}",
        "{\"toString\":[]}",
        "{\"toString\":{}}",
        "{\"toString\":null,\"valueOf\":0}",
    }) |body| try expectStringPrimitiveError(body);
}

test "P12 JSJSON String propagates primitive conversion failure through nested arrays" {
    for ([_][]const u8{
        "[{\"toString\":null}]",
        "[[[{\"toString\":null}]]]",
        "[0,[\"prefix\",{\"toString\":null}],2]",
        "[null,{},[[{\"toString\":[]}]],false]",
    }) |body| try expectStringPrimitiveError(body);
}

test "P12 JSJSON Number rejects every non-callable own toString" {
    for ([_][]const u8{
        "{\"toString\":null}",
        "{\"toString\":false}",
        "{\"toString\":0}",
        "{\"toString\":\"not callable\"}",
        "{\"toString\":[]}",
        "{\"toString\":{}}",
        "{\"toString\":null,\"valueOf\":0}",
    }) |body| {
        var parsed = try js.parse(alloc, body);
        defer parsed.deinit();
        try std.testing.expectError(error.CannotConvertToPrimitive, js.toNumber(parsed.value));
    }
}

test "P12 JSJSON Number propagates primitive conversion failure before multiitem array NaN" {
    for ([_][]const u8{
        "[{\"toString\":null}]",
        "[[[{\"toString\":null}]]]",
        "[{\"toString\":null},0]",
        "[0,{\"toString\":null}]",
        "[0,[\"prefix\",{\"toString\":null}],2]",
        "[null,{},[[{\"toString\":[]}]],false]",
        "[[0,1],[{\"toString\":null}]]",
        "[false,[\"already NaN\",{\"toString\":false}]]",
    }) |body| {
        var parsed = try js.parse(alloc, body);
        defer parsed.deinit();
        try std.testing.expectError(error.CannotConvertToPrimitive, js.toNumber(parsed.value));
    }
    // Successful conversions still follow Array#join, not leaf Number coercion.
    for ([_][]const u8{ "[0,1]", "[[],[]]", "[[0,1]]", "[{},0]", "[false]" }) |body| {
        var parsed = try js.parse(alloc, body);
        defer parsed.deinit();
        try std.testing.expect(std.math.isNan(try js.toNumber(parsed.value)));
    }
}

test "P12 JSJSON Number coercion accepts JS whitespace radix strings and array primitives" {
    try std.testing.expectEqual(@as(f64, 0), try js.toNumber(.null));
    try std.testing.expectEqual(@as(f64, 1), try js.toNumber(.{ .bool = true }));
    try std.testing.expectEqual(@as(f64, 16), try js.toNumber(.{ .string = "\u{feff} 0x10\u{a0}" }));
    try std.testing.expectEqual(@as(f64, 5), try js.toNumber(.{ .string = "0b101" }));
    try std.testing.expectEqual(@as(f64, 63), try js.toNumber(.{ .string = "0o77" }));
    try std.testing.expectEqual(@as(f64, 0.5), try js.toNumber(.{ .string = "+.5" }));
    try std.testing.expect(std.math.isNan(try js.toNumber(null)));
    try std.testing.expect(std.math.isNan(try js.toNumber(.{ .string = "-0x10" })));
    try std.testing.expect(std.math.isNan(try js.toNumber(.{ .object = &.{} })));
    try std.testing.expectEqual(@as(f64, 0), try js.toNumber(.{ .array = &.{} }));
    const inner = [_]js.Value{.{ .string = "42" }};
    const outer = [_]js.Value{.{ .array = &inner }};
    try std.testing.expectEqual(@as(f64, 42), try js.toNumber(.{ .array = &outer }));
}

test "P12 JSJSON rejects malformed syntax with native InvalidJson" {
    for ([_][]const u8{
        "", " ", "[1,]", "{\"x\":1,}", "{\"x\" 1}", "{x:1}", "[", "{", "[1}",
        "01", "+1", ".1", "1.", "1e", "1e+", "NaN", "Infinity", "true false", "null x",
        "\"\\x20\"", "\"\\u123\"", "\"\n\"", "\"unterminated", "\x00", "\xc2\xa0null",
    }) |body| {
        errdefer std.debug.print("P12 JSJSON unexpectedly accepted: {s}\n", .{body});
        try std.testing.expectError(error.InvalidJson, js.parse(alloc, body));
    }
}

test "P12 JSJSON inclusive 8 MiB input and 1024 container depth limits" {
    const body = try alloc.alloc(u8, js.max_input_bytes + 1);
    defer alloc.free(body);
    @memset(body, ' ');
    @memcpy(body[0..4], "null");
    var full = try js.parse(alloc, body[0..js.max_input_bytes]);
    defer full.deinit();
    try std.testing.expectError(error.InputTooLarge, js.parse(alloc, body));

    var nested: [2 * (js.max_depth + 1) + 1]u8 = undefined;
    @memset(nested[0 .. js.max_depth + 1], '[');
    nested[js.max_depth + 1] = '0';
    @memset(nested[js.max_depth + 2 ..], ']');
    var deep = try js.parse(alloc, nested[1 .. nested.len - 1]);
    defer deep.deinit();
    const text = try js.stringify(alloc, deep.value);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(nested[1 .. nested.len - 1], text);
    try std.testing.expectError(error.DepthLimit, js.parse(alloc, &nested));
}

test "P12 JSJSON strings own their input and rendered text outlives Parsed" {
    const source = "{\"key\":\"value\",\"escaped\":\"\\ud800\",\"nested\":[\"child\"]}";
    const body = try alloc.dupe(u8, source);
    defer alloc.free(body);
    const rendered = blk: {
        var parsed = try js.parse(alloc, body);
        defer parsed.deinit();
        @memset(body, '?');
        const key = js.prop(parsed.value, "key") orelse return error.TestUnexpectedResult;
        const text = try js.toStr(alloc, key);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("value", text);
        break :blk try js.stringify(alloc, parsed.value);
    };
    defer alloc.free(rendered);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"key":"value","escaped":"\ud800","nested":["child"]}"
    ).expectEqual(rendered);
}

test "P12 JSJSON escapes keys code units and non-ASCII separators" {
    const out = try roundTrip(
        "{\"\\u0032\":0,\"2\":2,\"a\\u0000b\":\"\\b\\f\\n\\r\\t\\u0000\\u001f\\\"\\\\\\/\",\"\\ud800\":1,\"\\ud83d\\ude00\":2,\"😀\":3,\"lines\":\"\u{2028}\u{2029}\"}",
    );
    defer alloc.free(out);
    const want = "{\"2\":2,\"a\\u0000b\":\"\\b\\f\\n\\r\\t\\u0000\\u001f\\\"\\\\/\",\"\\ud800\":1,\"😀\":3,\"lines\":\"\u{2028}\u{2029}\"}";
    try std.testing.expectEqualStrings(want, out);
    const chain = try roundTrip("\"\\ud800\\ud800\\udc00\\udfff\"");
    defer alloc.free(chain);
    try std.testing.expectEqualStrings("\"\\ud800\u{10000}\\udfff\"", chain);
    for ([_][]const u8{
        "\"\\ud800\\u\"", "\"\\ud800\\u123\"", "\"\\ud800\\ug000\"", "\"\\u000g\"", "\"\\\"", "\"\t\"",
    }) |invalid| try std.testing.expectError(error.InvalidJson, js.parse(alloc, invalid));
}

test "P12 JSJSON caller-constructed objects normalize duplicates and enumeration order" {
    const fields = [_]js.Property{
        .{ .key = "b", .value = .{ .number = 1 } },
        .{ .key = "3", .value = .{ .number = 3 } },
        .{ .key = "a", .value = .{ .number = 2 } },
        .{ .key = "1", .value = .{ .number = 1 } },
        .{ .key = "b", .value = .{ .number = 9 } },
        .{ .key = "0", .value = .{ .number = 0 } },
        .{ .key = "-0", .value = .null },
    };
    const out = try js.stringify(alloc, .{ .object = &fields });
    defer alloc.free(out);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"0":0,"1":1,"3":3,"b":9,"a":2,"-0":null}"
    ).expectEqual(out);
    try std.testing.expectEqual(@as(f64, 9), try number(js.prop(.{ .object = &fields }, "b")));
}

test "P12 JSJSON String handles nonfinite numbers and rejects invalid WTF-8" {
    const values = [_]js.Value{
        .{ .number = std.math.nan(f64) }, .{ .number = std.math.inf(f64) }, .{ .number = -std.math.inf(f64) }, .{ .number = -0.0 },
    };
    const text = try js.toStr(alloc, .{ .array = &values });
    defer alloc.free(text);
    try std.testing.expectEqualStrings("NaN,Infinity,-Infinity,0", text);
    const out = try js.stringify(alloc, .{ .array = &values });
    defer alloc.free(out);
    try oh.snap(@src(),
        \\[]u8
        \\  "[null,null,null,0]"
    ).expectEqual(out);
    for ([_][]const u8{ "\xff", "\xc0\x80", "\xf4\x90\x80\x80", "\xe2\x82" }) |invalid| {
        try std.testing.expectError(error.InvalidValue, js.stringify(alloc, .{ .string = invalid }));
        try std.testing.expectError(error.InvalidValue, js.toStr(alloc, .{ .string = invalid }));
    }
    const pair = try js.stringify(alloc, .{ .string = "\xed\xa0\xbd\xed\xb8\x80" });
    defer alloc.free(pair);
    try std.testing.expectEqualStrings("\"😀\"", pair);
}

test "P12 JSJSON Number grammar signed zero and exact radix rounding" {
    const Case = struct { text: []const u8, want: f64 };
    for ([_]Case{
        .{ .text = "", .want = 0 },
        .{ .text = " \t\r\n\x0b\x0c\u{3000}", .want = 0 },
        .{ .text = "1.", .want = 1 },
        .{ .text = "01", .want = 1 },
        .{ .text = ".5e2", .want = 50 },
        .{ .text = "-.5", .want = -0.5 },
        .{ .text = "+Infinity", .want = std.math.inf(f64) },
        .{ .text = "-Infinity", .want = -std.math.inf(f64) },
        .{ .text = "1e9999", .want = std.math.inf(f64) },
        .{ .text = "0Xff", .want = 255 },
        .{ .text = "0B101", .want = 5 },
        .{ .text = "0O77", .want = 63 },
        .{ .text = "0x20000000000001", .want = 9007199254740992 },
        .{ .text = "0x20000000000003", .want = 9007199254740996 },
        .{ .text = "0x2000000000000100", .want = 2305843009213693952 },
        .{ .text = "0x2000000000000101", .want = 2305843009213694464 },
        .{ .text = "0x2000000000000300", .want = 2305843009213694976 },
    }) |case| {
        errdefer std.debug.print("P12 JSJSON Number({s})\n", .{case.text});
        try std.testing.expectEqual(case.want, try js.toNumber(.{ .string = case.text }));
    }
    for ([_][]const u8{
        "NaN", "inf", "infinity", "+", "-", ".", "1e", "1e+", "1_0", "0x", "+0x1", "-0b1", "0o8", "0b2", "0x1p2", "1 2", "\u{180e}1", "1\x00", "\xed\xa0\x80",
    }) |invalid| try std.testing.expect(std.math.isNan(try js.toNumber(.{ .string = invalid })));
    try std.testing.expect(std.math.signbit(try js.toNumber(.{ .string = "-1e-9999" })));
    try std.testing.expect(std.math.signbit(try js.toNumber(.{ .number = -0.0 })));
    try std.testing.expect(!std.math.signbit(try js.toNumber(.{ .array = &.{.{ .number = -0.0 }} })));
    try std.testing.expect(std.math.isNan(try js.toNumber(.{ .array = &.{.{ .bool = true }} })));
    try std.testing.expectEqual(@as(f64, 0), try js.toNumber(.{ .array = &.{.null} }));
    var huge: [260]u8 = undefined;
    @memcpy(huge[0..3], "0x1");
    @memset(huge[3..259], '0');
    huge[259] = 'z';
    try std.testing.expect(std.math.isInf(try js.toNumber(.{ .string = huge[0..259] })));
    try std.testing.expect(std.math.isNan(try js.toNumber(.{ .string = &huge })));
}

test "P12 JSJSON constructed output is not limited by the response input cap" {
    const chunk: [1024]u8 = @splat('x');
    const items: [1024]js.Value = @splat(.{ .string = &chunk });
    const groups: [49]js.Value = @splat(.{ .array = &items });
    const text = try js.toStr(alloc, .{ .array = &groups });
    defer alloc.free(text);
    // This exceeds even six times the input cap, without a large source body.
    try std.testing.expectEqual(@as(usize, 49 * 1024 * (1024 + 1) - 1), text.len);
    try std.testing.expectEqual(@as(usize, 49 * 1024 - 1), std.mem.count(u8, text, ","));
    try std.testing.expectEqual(@as(u8, 'x'), text[0]);
    try std.testing.expectEqual(@as(u8, 'x'), text[text.len - 1]);
}

test "P12 JSJSON iterative text depth includes empty containers" {
    var nodes: [js.max_depth + 1]js.Value = undefined;
    nodes[0] = .{ .array = &.{} };
    for (nodes[1..], 1..) |*node, i| node.* = .{ .array = nodes[i - 1 .. i] };
    const text = try js.toStr(alloc, nodes[js.max_depth - 1]);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("", text);
    try std.testing.expectEqual(@as(f64, 0), try js.toNumber(nodes[js.max_depth - 1]));
    try std.testing.expectError(error.DepthLimit, js.toNumber(nodes[js.max_depth]));
    try std.testing.expectError(error.DepthLimit, js.toStr(alloc, nodes[js.max_depth]));
    try std.testing.expectError(error.DepthLimit, js.stringify(alloc, nodes[js.max_depth]));

    var objects: [js.max_depth]js.Property = undefined;
    for (&objects, 0..) |*field, i| {
        field.* = .{ .key = "x", .value = if (i == 0) .{ .object = &.{} } else .{ .object = objects[i - 1 .. i] } };
    }
    try std.testing.expectError(error.DepthLimit, js.stringify(alloc, .{ .object = objects[js.max_depth - 1 ..] }));
}

fn allocationCase(a: std.mem.Allocator, malformed: bool) !void {
    const source = "{\"z\":[null,\"\\ud800\",\"\xe2\x82\",1e400,{\"z\":1,\"0\":2}],\"2\":0,\"a\":\"owned\",\"z\":[],\"10\":10,\"end\":true}";
    if (malformed) {
        if (js.parse(a, source[0 .. source.len - 1])) |value| {
            var unexpected = value;
            unexpected.deinit();
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.InvalidJson => return,
            else => return err,
        }
    }
    const body = try a.dupe(u8, source);
    defer a.free(body);
    var parsed = try js.parse(a, body);
    defer parsed.deinit();
    @memset(body, '!');
    const out = try js.stringify(a, parsed.value);
    defer a.free(out);
    var again = try js.parse(a, out);
    defer again.deinit();
    const text = try js.toStr(a, .{ .array = &.{ again.value, .{ .number = -1.5 }, .null, .{ .string = "\xed\xa0\x80" } } });
    defer a.free(text);
    try std.testing.expectEqualStrings("[object Object],-1.5,,\xed\xa0\x80", text);
}

test "P12 JSJSON every allocation failure propagates and frees partial ownership" {
    // Arena growth can vary by address, so sweep actual failure indices rather
    // than relying on checkAllAllocationFailures' fixed allocation count.
    for ([_]bool{ false, true }) |malformed| {
        var index: usize = 0;
        while (index < 512) : (index += 1) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
            if (allocationCase(failing.allocator(), malformed)) |_| {
                try std.testing.expect(!failing.has_induced_failure);
                try std.testing.expect(index > 0);
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            }
        }
        try std.testing.expect(index < 512);
    }
}

fn robustCase(body: []const u8) !void {
    var parsed = js.parse(alloc, body) catch |err| switch (err) {
        error.InvalidJson, error.InputTooLarge, error.DepthLimit => return,
        else => return err,
    };
    defer parsed.deinit();
    const text = try js.stringify(alloc, parsed.value);
    defer alloc.free(text);
    var again = try js.parse(alloc, text);
    defer again.deinit();
    const canonical = try js.stringify(alloc, again.value);
    defer alloc.free(canonical);
    try std.testing.expectEqualStrings(text, canonical);
}

test "P12 JSJSON deterministic crap-and-mutate keeps typed outcomes and canonical replay" {
    var prng = std.Random.DefaultPrng.init(0x5031324a534f4e);
    const random = prng.random();
    var garbage: [256]u8 = undefined;
    for (0..512) |i| {
        random.bytes(&garbage);
        try robustCase(garbage[0 .. i % garbage.len]);
    }
    const seeds = [_][]const u8{
        "null", "-1.25e+30", "\"\\ud800\\udc00\\u0000\"", "[1,true,null,[],{}]", "{\"0\":0,\"x\":[1,2],\"x\":3}", "\xef\xbb\xbf\"\xe2\x82\"",
    };
    var mutation: [256]u8 = undefined;
    for (seeds) |seed| {
        try robustCase(seed);
        for (0..seed.len) |at| {
            @memcpy(mutation[0..seed.len], seed);
            mutation[at] = random.int(u8);
            try robustCase(mutation[0..seed.len]);
            @memcpy(mutation[0..at], seed[0..at]);
            @memcpy(mutation[at..][0 .. seed.len - at - 1], seed[at + 1 ..]);
            try robustCase(mutation[0 .. seed.len - 1]);
            @memcpy(mutation[0..at], seed[0..at]);
            mutation[at] = random.int(u8);
            @memcpy(mutation[at + 1 ..][0 .. seed.len - at], seed[at..]);
            try robustCase(mutation[0 .. seed.len + 1]);
        }
    }
}
