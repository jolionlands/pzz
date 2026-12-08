//! Focused native-provider regressions. Run with iog and ohsnap imports.
const std = @import("std");
const hc = @import("core/providers/http_client.zig");
const Cfg = @import("core/providers/openai.zig").Cfg;
const OhSnap = @import("ohsnap");

comptime {
    _ = @import("core/providers/oauth_callback.zig");
}

fn expectFrames(body: *std.Io.Reader) !void {
    var stream = hc.testStream(Cfg);
    defer stream.arena.deinit();
    stream.body_rdr = body;
    const oh = OhSnap{};

    const first = (try stream.stream.next()) orelse return error.TestUnexpectedResult;
    try oh.snap(@src(),
        \\[]const u8
        \\  "first"
    ).expectEqual(switch (first) {
        .text => |text| text,
        else => return error.TestUnexpectedResult,
    });
    const second = (try stream.stream.next()) orelse return error.TestUnexpectedResult;
    try oh.snap(@src(),
        \\[]const u8
        \\  "second"
    ).expectEqual(switch (second) {
        .text => |text| text,
        else => return error.TestUnexpectedResult,
    });
    try std.testing.expect((try stream.stream.next()) == null);
    try std.testing.expect((try stream.stream.next()) == null);
    try std.testing.expect(stream.done);
}

test "w01 SSE consumes LF and CRLF across buffered records and blank events" {
    var source = std.Io.Reader.fixed(
        "\r\n: keepalive\r\nevent: delta\r\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"first\"}\r\n\r\n" ++
            "data:{\"type\":\"response.output_text.delta\",\"delta\":\"second\"}\n\n" ++
            "data: [DONE]\n\n",
    );
    var buf: [80]u8 = undefined;
    var body = source.limited(.unlimited, &buf);
    try expectFrames(&body.interface);
}

test "w01 SSE preserves the unterminated final data record" {
    var body = std.Io.Reader.fixed(
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"first\"}\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"second\"}",
    );
    try expectFrames(&body);
}

test "w01 SSE oversized line fails before a later valid response can succeed" {
    var source = std.Io.Reader.fixed(
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"" ++
            "this oversized record must fail instead of disappearing from the stream" ++
            "\"}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"first\"}\n\n",
    );
    var buf: [80]u8 = undefined;
    var body = source.limited(.unlimited, &buf);
    var stream = hc.testStream(Cfg);
    defer stream.arena.deinit();
    stream.body_rdr = &body.interface;
    stream.max_line_bytes = 80;

    try std.testing.expectError(error.StreamTooLong, stream.stream.next());
    try std.testing.expect((try stream.stream.next()) == null);
    try std.testing.expect(stream.done);
}

test "w01 SSE streams records larger than the transfer buffer" {
    const alloc = std.testing.allocator;
    const big_delta = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(big_delta);
    @memset(big_delta, 'a');

    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(alloc);
    try payload.appendSlice(alloc, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"");
    try payload.appendSlice(alloc, big_delta);
    try payload.appendSlice(alloc, "\"}\r\n\r\n");
    try payload.appendSlice(alloc, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"tail\"}\n\n");

    var source = std.Io.Reader.fixed(payload.items);
    var buf: [80]u8 = undefined;
    var body = source.limited(.unlimited, &buf);
    var stream = hc.testStream(Cfg);
    defer stream.arena.deinit();
    stream.body_rdr = &body.interface;

    const first = (try stream.stream.next()) orelse return error.TestUnexpectedResult;
    switch (first) {
        .text => |text| try std.testing.expectEqualStrings(big_delta, text),
        else => return error.TestUnexpectedResult,
    }
    const second = (try stream.stream.next()) orelse return error.TestUnexpectedResult;
    switch (second) {
        .text => |text| try std.testing.expectEqualStrings("tail", text),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect((try stream.stream.next()) == null);
    try std.testing.expect(stream.done);
}

test "w01 readSseLine preserves exact-boundary and unterminated oversized lines" {
    const alloc = std.testing.allocator;

    // Exact multiple of buffer size (160 bytes) with no trailing newline.
    var exact_eof_data: [160]u8 = undefined;
    @memset(&exact_eof_data, 'x');
    var src1 = std.Io.Reader.fixed(&exact_eof_data);
    var buf1: [80]u8 = undefined;
    var rdr1 = src1.limited(.unlimited, &buf1);

    const line1 = (try hc.readSseLine(alloc, &rdr1.interface, 160)) orelse return error.TestUnexpectedResult;
    defer line1.deinit(alloc);
    try std.testing.expect(line1.owned);
    try std.testing.expectEqualStrings(&exact_eof_data, line1.slice);
    try std.testing.expect((try hc.readSseLine(alloc, &rdr1.interface, 160)) == null);

    // Exact max_bytes boundary (80 bytes + '\n') with an 80-byte buffer.
    var exact_nl_data: [81]u8 = undefined;
    @memset(exact_nl_data[0..80], 'y');
    exact_nl_data[80] = '\n';
    var src2 = std.Io.Reader.fixed(&exact_nl_data);
    var buf2: [80]u8 = undefined;
    var rdr2 = src2.limited(.unlimited, &buf2);

    const line2 = (try hc.readSseLine(alloc, &rdr2.interface, 80)) orelse return error.TestUnexpectedResult;
    defer line2.deinit(alloc);
    try std.testing.expectEqualStrings(exact_nl_data[0..80], line2.slice);
    try std.testing.expect((try hc.readSseLine(alloc, &rdr2.interface, 80)) == null);
}
