//! H3 transform-stage assertions. Called by pi_wire's test import so private
//! production grouping/transformation are tested without a new public API.
const std = @import("std");
const pj = @import("../pi_stream_json.zig");
const fixture = @import("c06_thinking_wire_test.zig");
const a = std.testing.allocator;
const Allocator = std.mem.Allocator;

fn field(alloc: Allocator, object: *pj.Object, key: []const u8, value: pj.Value) !void {
    try object.properties.put(alloc, key, value);
}

fn blockValue(alloc: Allocator, block: anytype) !pj.Value {
    var out: pj.Object = .{};
    switch (block) {
        .text => |text| {
            try field(alloc, &out, "type", .{ .string = "text" });
            try field(alloc, &out, "text", .{ .string = text });
        },
        .thinking => |thought| {
            try field(alloc, &out, "type", .{ .string = "thinking" });
            try field(alloc, &out, "thinking", .{ .string = thought.text });
            if (thought.signature) |signature| try field(alloc, &out, "thinkingSignature", .{ .string = signature });
            if (thought.redacted) |redacted| try field(alloc, &out, "redacted", .{ .bool = redacted });
        },
        .call => |call| {
            try field(alloc, &out, "type", .{ .string = "toolCall" });
            try field(alloc, &out, "id", .{ .string = call.id });
            try field(alloc, &out, "name", .{ .string = call.name });
            try field(alloc, &out, "arguments", call.live_args orelse return error.MissingLiveArguments);
            if (call.thought_signature) |signature| try field(alloc, &out, "thoughtSignature", .{ .string = signature });
        },
    }
    return .{ .object = out };
}

pub fn actualRows(comptime Impl: type) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const reference = try fixture.oracle(ar);
    var count: usize = 0;
    var failures: usize = 0;
    for (reference.object.get("rows").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("group").?.string, "transform")) continue;
        const input = (try fixture.oracleValue(ar, row.object.get("input").?)).object;
        const expected = try fixture.oracleValue(ar, row.object.get("result").?);
        const before = try pj.stringify(ar, .{ .object = input }, .{ .max_depth = 128 });
        const req = try fixture.request(ar, input);
        const target = try fixture.resolved(ar, input);
        const grouped = try Impl.groupMessages(ar, req);
        const transformed = try Impl.transformMessages(ar, &target, grouped.items);
        try std.testing.expectEqual(@as(usize, 1), transformed.len);
        const blocks = transformed[0].assistant.blocks;
        const actual = try ar.alloc(pj.Value, blocks.len);
        for (blocks, actual) |block, *dst| dst.* = try blockValue(ar, block);
        fixture.sameValue(ar, expected.array[0].object.get("content").?, .{ .array = actual }) catch |err| {
            std.debug.print("H3 transform FAIL {s}: {s}\n", .{ row.object.get("id").?.string, @errorName(err) });
            failures += 1;
        };
        try std.testing.expectEqualStrings(before, try pj.stringify(ar, .{ .object = input }, .{ .max_depth = 128 }));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 24), count);
    try std.testing.expectEqual(@as(usize, 0), failures);
}
