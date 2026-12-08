//! MCP stdio framing: JSON-RPC 2.0 messages, one message per line.
//!
//! Pure and std-only: no I/O, no process spawning, no iog import. The
//! builders return the bytes of one message (a single JSON object with no
//! trailing newline); the transport writes those bytes followed by '\n'.
//! The parser consumes one such line — a trailing '\n' or "\r\n" is
//! insignificant JSON whitespace and is tolerated — and classifies it into a
//! request, a response (result or error object), or a notification.
//!
//! Fail closed: malformed JSON, a missing or wrong "jsonrpc" version member,
//! unknown members, an id that is neither integer nor string, an empty
//! method name, and messages that cannot be classified unambiguously are all
//! explicit errors.

const std = @import("std");

/// The only JSON-RPC version this framing accepts and emits.
pub const version = "2.0";

/// Request/response correlation id. JSON-RPC permits integer and string
/// ids. A JSON null id is rejected: it cannot be told apart from an absent
/// id (the notification case), so accepting it would make framing
/// ambiguous.
pub const Id = union(enum) {
    integer: i64,
    string: []const u8,

    pub fn eql(a: Id, b: Id) bool {
        return switch (a) {
            .integer => |n| switch (b) {
                .integer => |m| n == m,
                .string => false,
            },
            .string => |s| switch (b) {
                .string => |t| std.mem.eql(u8, s, t),
                .integer => false,
            },
        };
    }
};

/// The "error" member of a JSON-RPC error response.
pub const ResponseError = struct {
    code: i64,
    message: []const u8,
    /// Optional free-form payload; absent when the peer sent none.
    data: ?std.json.Value = null,
};

/// A JSON-RPC request: method plus id, optional params.
pub const Request = struct {
    id: Id,
    method: []const u8,
    params: ?std.json.Value = null,
};

/// A JSON-RPC notification: method, optional params, never an id.
pub const Notification = struct {
    method: []const u8,
    params: ?std.json.Value = null,
};

/// A JSON-RPC response: id plus exactly one of result / error.
pub const Response = struct {
    id: Id,
    payload: union(enum) {
        result: std.json.Value,
        err: ResponseError,
    },
};

/// One parsed framing message.
pub const Message = union(enum) {
    request: Request,
    response: Response,
    notification: Notification,
};

pub const ParseError = std.json.ParseError(std.json.Scanner) || error{
    /// The root of the document is not a JSON object.
    ExpectedObject,
    /// A top-level member is not one of jsonrpc/method/params/id/result/error.
    UnknownField,
    /// The "jsonrpc" member is absent.
    MissingVersion,
    /// The "jsonrpc" member is not the string "2.0".
    WrongVersion,
    /// "method" is not a non-empty string.
    InvalidMethod,
    /// "id" is present but is neither a JSON integer nor a JSON string.
    InvalidId,
    /// The message matches both call and response shapes (a method plus
    /// result/error, both result and error, or params on a response), so it
    /// cannot be classified.
    AmbiguousMessage,
    /// No method and neither result nor error: not any JSON-RPC message.
    MissingResultOrError,
    /// A response without an "id" member.
    MissingId,
    /// The "error" member is not an object holding an integer "code", a
    /// string "message", and optionally "data".
    InvalidErrorObject,
};

pub const BuildError = std.mem.Allocator.Error || error{InvalidMethod};

// ── Builders ─────────────────────────────────────────────────────────────

/// Build a request line:
/// {"jsonrpc":"2.0","id":<id>,"method":<method>[,"params":<params>]}.
/// The returned slice is owned by the caller; append '\n' when writing it
/// to a stdio pipe.
pub fn buildRequest(alloc: std.mem.Allocator, id: Id, method: []const u8, params: ?std.json.Value) BuildError![]u8 {
    if (method.len == 0) return error.InvalidMethod;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    // An Allocating writer only ever fails on OOM.
    writeRequestLine(&js, id, method, params) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Build a notification line (no id):
/// {"jsonrpc":"2.0","method":<method>[,"params":<params>]}.
pub fn buildNotification(alloc: std.mem.Allocator, method: []const u8, params: ?std.json.Value) BuildError![]u8 {
    if (method.len == 0) return error.InvalidMethod;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    writeNotificationLine(&js, method, params) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Build a success response line:
/// {"jsonrpc":"2.0","id":<id>,"result":<result>}.
pub fn buildResult(alloc: std.mem.Allocator, id: Id, result: std.json.Value) BuildError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    writeResultLine(&js, id, result) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Build an error response line:
/// {"jsonrpc":"2.0","id":<id>,"error":{"code":<code>,"message":<message>[,"data":<data>]}}.
pub fn buildError(alloc: std.mem.Allocator, id: Id, code: i64, message: []const u8, data: ?std.json.Value) BuildError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    writeErrorLine(&js, id, code, message, data) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeRequestLine(js: *std.json.Stringify, id: Id, method: []const u8, params: ?std.json.Value) std.Io.Writer.Error!void {
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write(version);
    try js.objectField("id");
    try writeId(js, id);
    try js.objectField("method");
    try js.write(method);
    if (params) |p| {
        try js.objectField("params");
        try js.write(p);
    }
    try js.endObject();
}

fn writeNotificationLine(js: *std.json.Stringify, method: []const u8, params: ?std.json.Value) std.Io.Writer.Error!void {
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write(version);
    try js.objectField("method");
    try js.write(method);
    if (params) |p| {
        try js.objectField("params");
        try js.write(p);
    }
    try js.endObject();
}

fn writeResultLine(js: *std.json.Stringify, id: Id, result: std.json.Value) std.Io.Writer.Error!void {
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write(version);
    try js.objectField("id");
    try writeId(js, id);
    try js.objectField("result");
    try js.write(result);
    try js.endObject();
}

fn writeErrorLine(js: *std.json.Stringify, id: Id, code: i64, message: []const u8, data: ?std.json.Value) std.Io.Writer.Error!void {
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write(version);
    try js.objectField("id");
    try writeId(js, id);
    try js.objectField("error");
    try js.beginObject();
    try js.objectField("code");
    try js.write(code);
    try js.objectField("message");
    try js.write(message);
    if (data) |d| {
        try js.objectField("data");
        try js.write(d);
    }
    try js.endObject();
    try js.endObject();
}

fn writeId(js: *std.json.Stringify, id: Id) std.Io.Writer.Error!void {
    switch (id) {
        .integer => |n| try js.write(n),
        .string => |s| try js.write(s),
    }
}

// ── Parser ───────────────────────────────────────────────────────────────

/// One parsed line plus the arena that owns every slice reachable from it.
pub const Parsed = struct {
    parsed: std.json.Parsed(std.json.Value),
    message: Message,

    pub fn deinit(self: *Parsed) void {
        self.parsed.deinit();
    }
};

/// Parse one newline-delimited line into a Message. The returned Parsed owns
/// all memory derived from `line`, which may be reused once parseLine
/// returns. Call `Parsed.deinit()` when done.
pub fn parseLine(alloc: std.mem.Allocator, line: []const u8) ParseError!Parsed {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{
        // Strings/arrays are copied into the parsed arena, so the result does
        // not alias `line`. duplicate_field_behavior defaults to .@"error",
        // which makes duplicate members fail closed as error.DuplicateField.
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();

    return .{ .parsed = parsed, .message = try classify(parsed.value) };
}

const known_fields = std.StaticStringMap(void).initComptime(.{
    .{ "jsonrpc", {} },
    .{ "method", {} },
    .{ "params", {} },
    .{ "id", {} },
    .{ "result", {} },
    .{ "error", {} },
});

const known_error_fields = std.StaticStringMap(void).initComptime(.{
    .{ "code", {} },
    .{ "message", {} },
    .{ "data", {} },
});

fn classify(root: std.json.Value) ParseError!Message {
    if (root != .object) return error.ExpectedObject;
    const obj = root.object;

    // Fail closed on members this framing does not understand.
    for (obj.keys()) |k| {
        if (!known_fields.has(k)) return error.UnknownField;
    }

    const ver = obj.get("jsonrpc") orelse return error.MissingVersion;
    if (ver != .string or !std.mem.eql(u8, ver.string, version)) return error.WrongVersion;

    const method_v = obj.get("method");
    const params_v = obj.get("params");
    const result_v = obj.get("result");
    const error_v = obj.get("error");
    const id_v = obj.get("id");

    if (method_v) |mv| {
        // Call shape: result/error alongside a method is unclassifiable.
        if (result_v != null or error_v != null) return error.AmbiguousMessage;
        if (mv != .string or mv.string.len == 0) return error.InvalidMethod;
        if (id_v) |iv| {
            return .{ .request = .{
                .id = try parseId(iv),
                .method = mv.string,
                .params = params_v,
            } };
        }
        return .{ .notification = .{ .method = mv.string, .params = params_v } };
    }

    // Response shape: exactly one of result / error, an id, and no params.
    if (result_v != null and error_v != null) return error.AmbiguousMessage;
    if (params_v != null) return error.AmbiguousMessage;
    if (result_v == null and error_v == null) return error.MissingResultOrError;
    const id = try parseId(id_v orelse return error.MissingId);
    if (result_v) |rv| {
        return .{ .response = .{ .id = id, .payload = .{ .result = rv } } };
    }
    return .{ .response = .{ .id = id, .payload = .{ .err = try parseErrorObject(error_v.?) } } };
}

fn parseId(v: std.json.Value) ParseError!Id {
    return switch (v) {
        .integer => |n| .{ .integer = n },
        .string => |s| .{ .string = s },
        // null, booleans, floats, out-of-range number strings, arrays and
        // objects are not usable correlation ids.
        else => error.InvalidId,
    };
}

fn parseErrorObject(v: std.json.Value) ParseError!ResponseError {
    if (v != .object) return error.InvalidErrorObject;
    const obj = v.object;
    for (obj.keys()) |k| {
        if (!known_error_fields.has(k)) return error.InvalidErrorObject;
    }
    const code_v = obj.get("code") orelse return error.InvalidErrorObject;
    if (code_v != .integer) return error.InvalidErrorObject;
    const message_v = obj.get("message") orelse return error.InvalidErrorObject;
    if (message_v != .string) return error.InvalidErrorObject;
    return .{
        .code = code_v.integer,
        .message = message_v.string,
        .data = obj.get("data"),
    };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn parseParams(raw: []const u8) !std.json.Parsed(std.json.Value) {
    // Test helper: parse a params/result fragment. Strings alias `raw`,
    // which outlives the assertion in every test below.
    return std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
}

test "build request with integer id and params" {
    var params = try parseParams("{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}");
    defer params.deinit();

    const line = try buildRequest(testing.allocator, .{ .integer = 1 }, "initialize", params.value);
    defer testing.allocator.free(line);

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}}",
        line,
    );

    // Round trip.
    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();
    switch (msg.message) {
        .request => |req| {
            try testing.expect(req.id.eql(.{ .integer = 1 }));
            try testing.expectEqualStrings("initialize", req.method);
            const p = req.params orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(
                "2025-06-18",
                p.object.get("protocolVersion").?.string,
            );
        },
        else => return error.TestUnexpectedResult,
    }
}

test "build request with string id and no params" {
    const line = try buildRequest(testing.allocator, .{ .string = "req-9" }, "tools/call", null);
    defer testing.allocator.free(line);

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":\"req-9\",\"method\":\"tools/call\"}",
        line,
    );

    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();
    switch (msg.message) {
        .request => |req| {
            try testing.expect(req.id.eql(.{ .string = "req-9" }));
            try testing.expectEqualStrings("tools/call", req.method);
            try testing.expect(req.params == null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "build notification with and without params" {
    const bare = try buildNotification(testing.allocator, "notifications/initialized", null);
    defer testing.allocator.free(bare);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        bare,
    );

    var msg = try parseLine(testing.allocator, bare);
    defer msg.deinit();
    switch (msg.message) {
        .notification => |n| {
            try testing.expectEqualStrings("notifications/initialized", n.method);
            try testing.expect(n.params == null);
        },
        else => return error.TestUnexpectedResult,
    }

    var params = try parseParams("{\"progress\":1,\"total\":2}");
    defer params.deinit();
    const full = try buildNotification(testing.allocator, "notifications/progress", params.value);
    defer testing.allocator.free(full);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1,\"total\":2}}",
        full,
    );
}

test "build result response" {
    var result = try parseParams("{\"tools\":[{\"name\":\"read\"}]}");
    defer result.deinit();

    const line = try buildResult(testing.allocator, .{ .integer = 2 }, result.value);
    defer testing.allocator.free(line);

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"read\"}]}}",
        line,
    );

    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();
    switch (msg.message) {
        .response => |resp| {
            try testing.expect(resp.id.eql(.{ .integer = 2 }));
            switch (resp.payload) {
                .result => |r| try testing.expectEqualStrings(
                    "read",
                    r.object.get("tools").?.array.items[0].object.get("name").?.string,
                ),
                .err => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }
}

test "build error response with and without data" {
    var data = try parseParams("{\"method\":\"tools/cal\"}");
    defer data.deinit();

    const with_data = try buildError(testing.allocator, .{ .integer = 7 }, -32601, "Method not found", data.value);
    defer testing.allocator.free(with_data);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"Method not found\",\"data\":{\"method\":\"tools/cal\"}}}",
        with_data,
    );

    const bare = try buildError(testing.allocator, .{ .string = "q" }, -32600, "Invalid Request", null);
    defer testing.allocator.free(bare);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":\"q\",\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}",
        bare,
    );

    var msg = try parseLine(testing.allocator, with_data);
    defer msg.deinit();
    switch (msg.message) {
        .response => |resp| {
            try testing.expect(resp.id.eql(.{ .integer = 7 }));
            switch (resp.payload) {
                .err => |e| {
                    try testing.expectEqual(@as(i64, -32601), e.code);
                    try testing.expectEqualStrings("Method not found", e.message);
                    try testing.expectEqualStrings(
                        "tools/cal",
                        e.data.?.object.get("method").?.string,
                    );
                },
                .result => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }
}

test "build escapes strings" {
    const line = try buildRequest(testing.allocator, .{ .string = "a\"b" }, "foo\"bar", null);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\",\"method\":\"foo\\\"bar\"}",
        line,
    );

    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();
    try testing.expectEqualStrings("foo\"bar", msg.message.request.method);
    try testing.expect(msg.message.request.id.eql(.{ .string = "a\"b" }));
}

test "build rejects empty method" {
    try testing.expectError(
        error.InvalidMethod,
        buildRequest(testing.allocator, .{ .integer = 1 }, "", null),
    );
    try testing.expectError(
        error.InvalidMethod,
        buildNotification(testing.allocator, "", null),
    );
}

test "parse recorded initialize response" {
    // Sample line as emitted by a real MCP server on startup.
    const line = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"pz-mcp-fs\",\"version\":\"1.0\"}}}";
    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();

    switch (msg.message) {
        .response => |resp| {
            try testing.expect(resp.id.eql(.{ .integer = 0 }));
            const r = resp.payload.result;
            try testing.expectEqualStrings(
                "2025-06-18",
                r.object.get("protocolVersion").?.string,
            );
            try testing.expectEqualStrings(
                "pz-mcp-fs",
                r.object.get("serverInfo").?.object.get("name").?.string,
            );
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse recorded tools/call request" {
    const line = "{\"jsonrpc\":\"2.0\",\"id\":\"abc-1\",\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"path\":\"K:\\\\work\\\\a.txt\"}}}";
    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();

    switch (msg.message) {
        .request => |req| {
            try testing.expect(req.id.eql(.{ .string = "abc-1" }));
            try testing.expectEqualStrings("tools/call", req.method);
            try testing.expectEqualStrings(
                "K:\\work\\a.txt",
                req.params.?.object.get("arguments").?.object.get("path").?.string,
            );
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse recorded progress notification" {
    const line = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"tok\",\"progress\":0.5}}";
    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();

    switch (msg.message) {
        .notification => |n| {
            try testing.expectEqualStrings("notifications/progress", n.method);
            const p = n.params.?;
            try testing.expectEqualStrings("tok", p.object.get("progressToken").?.string);
            try testing.expectEqual(@as(f64, 0.5), p.object.get("progress").?.float);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse recorded error response" {
    const line = "{\"jsonrpc\":\"2.0\",\"id\":42,\"error\":{\"code\":-32602,\"message\":\"Invalid params\",\"data\":{\"field\":\"name\"}}}";
    var msg = try parseLine(testing.allocator, line);
    defer msg.deinit();

    switch (msg.message) {
        .response => |resp| {
            try testing.expect(resp.id.eql(.{ .integer = 42 }));
            switch (resp.payload) {
                .err => |e| {
                    try testing.expectEqual(@as(i64, -32602), e.code);
                    try testing.expectEqualStrings("Invalid params", e.message);
                    try testing.expectEqualStrings(
                        "name",
                        e.data.?.object.get("field").?.string,
                    );
                },
                .result => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse tolerates trailing newline and CRLF" {
    const bare = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}";
    const with_lf = bare ++ "\n";
    const with_crlf = bare ++ "\r\n";

    var a = try parseLine(testing.allocator, with_lf);
    defer a.deinit();
    try testing.expectEqualStrings("notifications/cancelled", a.message.notification.method);

    var b = try parseLine(testing.allocator, with_crlf);
    defer b.deinit();
    try testing.expectEqualStrings("notifications/cancelled", b.message.notification.method);
}

test "parse keeps explicit null params and null result" {
    var msg = try parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"ping\",\"params\":null}");
    defer msg.deinit();
    const params = msg.message.request.params orelse return error.TestUnexpectedResult;
    try testing.expect(params == .null);

    var resp = try parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}");
    defer resp.deinit();
    try testing.expect(resp.message.response.payload.result == .null);
}

test "parse rejects malformed json" {
    const inputs = [_][]const u8{ "", "   ", "{", "{\"jsonrpc\":", "{\"jsonrpc\":\"2.0\",}", "not json", "{\"jsonrpc\":\"2.0\",\"method\":\"m\"}}extra" };
    for (inputs) |raw| {
        var msg = parseLine(testing.allocator, raw) catch continue;
        msg.deinit();
        return error.TestUnexpectedSuccess;
    }
}

test "parse rejects non-object root" {
    try testing.expectError(error.ExpectedObject, parseLine(testing.allocator, "[]"));
    try testing.expectError(error.ExpectedObject, parseLine(testing.allocator, "42"));
    try testing.expectError(error.ExpectedObject, parseLine(testing.allocator, "\"s\""));
    try testing.expectError(error.ExpectedObject, parseLine(testing.allocator, "null"));
}

test "parse rejects unknown top-level member" {
    try testing.expectError(
        error.UnknownField,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null,\"bogus\":1}"),
    );
    try testing.expectError(
        error.UnknownField,
        parseLine(testing.allocator, "{\"JSONRPC\":\"2.0\",\"id\":1,\"method\":\"m\"}"),
    );
}

test "parse rejects missing version" {
    try testing.expectError(
        error.MissingVersion,
        parseLine(testing.allocator, "{\"id\":1,\"method\":\"ping\"}"),
    );
}

test "parse rejects wrong version" {
    try testing.expectError(
        error.WrongVersion,
        parseLine(testing.allocator, "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}"),
    );
    try testing.expectError(
        error.WrongVersion,
        parseLine(testing.allocator, "{\"jsonrpc\":2,\"id\":1,\"method\":\"ping\"}"),
    );
    try testing.expectError(
        error.WrongVersion,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2\",\"id\":1,\"method\":\"ping\"}"),
    );
}

test "parse rejects invalid method" {
    try testing.expectError(
        error.InvalidMethod,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":5}"),
    );
    try testing.expectError(
        error.InvalidMethod,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"\"}"),
    );
    try testing.expectError(
        error.InvalidMethod,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":null}"),
    );
}

test "parse rejects invalid id" {
    const inputs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":[],\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":null}",
    };
    for (inputs) |raw| {
        try testing.expectError(error.InvalidId, parseLine(testing.allocator, raw));
    }
}

test "parse rejects ambiguous messages" {
    const inputs = [_][]const u8{
        // method plus result
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"result\":null}",
        // method plus error
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"error\":{\"code\":-1,\"message\":\"x\"}}",
        // result plus error
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null,\"error\":{\"code\":-1,\"message\":\"x\"}}",
        // params without a method cannot be a call
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null,\"params\":{}}",
    };
    for (inputs) |raw| {
        try testing.expectError(error.AmbiguousMessage, parseLine(testing.allocator, raw));
    }
}

test "parse rejects message without result or error" {
    try testing.expectError(
        error.MissingResultOrError,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1}"),
    );
    try testing.expectError(
        error.MissingResultOrError,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\"}"),
    );
}

test "parse rejects response without id" {
    try testing.expectError(
        error.MissingId,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"result\":null}"),
    );
    try testing.expectError(
        error.MissingId,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-1,\"message\":\"x\"}}"),
    );
}

test "parse rejects invalid error objects" {
    const inputs = [_][]const u8{
        // not an object
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":5}",
        // missing code
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"message\":\"x\"}}",
        // non-integer code
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"-1\",\"message\":\"x\"}}",
        // missing message
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1}}",
        // non-string message
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1,\"message\":5}}",
        // unknown member inside the error object
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1,\"message\":\"x\",\"bogus\":1}}",
    };
    for (inputs) |raw| {
        try testing.expectError(error.InvalidErrorObject, parseLine(testing.allocator, raw));
    }
}

test "parse rejects duplicate members" {
    try testing.expectError(
        error.DuplicateField,
        parseLine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":2,\"method\":\"ping\"}"),
    );
}

test "round trip build then parse then rebuild" {
    var params = try parseParams("{\"name\":\"read\",\"arguments\":{\"path\":\"a.txt\"}}");
    defer params.deinit();
    var result = try parseParams("{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}");
    defer result.deinit();

    const cases = [_]Message{
        .{ .request = .{ .id = .{ .integer = 11 }, .method = "tools/call", .params = params.value } },
        .{ .request = .{ .id = .{ .string = "s-1" }, .method = "ping" } },
        .{ .notification = .{ .method = "notifications/initialized" } },
        .{ .response = .{ .id = .{ .integer = 12 }, .payload = .{ .result = result.value } } },
        .{ .response = .{ .id = .{ .string = "s-2" }, .payload = .{ .err = .{
            .code = -32603,
            .message = "Internal error",
        } } } },
    };

    for (cases) |case| {
        const first = try rebuild(testing.allocator, case);
        defer testing.allocator.free(first);

        var msg = try parseLine(testing.allocator, first);
        defer msg.deinit();

        const second = try rebuild(testing.allocator, msg.message);
        defer testing.allocator.free(second);

        try testing.expectEqualStrings(first, second);
    }
}

fn rebuild(alloc: std.mem.Allocator, msg: Message) BuildError![]u8 {
    return switch (msg) {
        .request => |r| buildRequest(alloc, r.id, r.method, r.params),
        .notification => |n| buildNotification(alloc, n.method, n.params),
        .response => |r| switch (r.payload) {
            .result => |res| buildResult(alloc, r.id, res),
            .err => |e| buildError(alloc, r.id, e.code, e.message, e.data),
        },
    };
}

test "id equality" {
    const a: Id = .{ .integer = 1 };
    const b: Id = .{ .integer = 1 };
    const c: Id = .{ .integer = 2 };
    const d: Id = .{ .string = "1" };
    try testing.expect(a.eql(b));
    try testing.expect(!a.eql(c));
    try testing.expect(!a.eql(d));
    try testing.expect(d.eql(.{ .string = "1" }));
    try testing.expect(!d.eql(.{ .string = "2" }));
}
