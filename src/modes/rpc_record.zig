//! Pi 1.4.0's RPC records (CLI-12).
//!
//! Pi's rpc mode answers every stdin command with one record (`docs/rpc.md` "Protocol records",
//! `dist/modes/rpc/rpc-mode.js:31-37`):
//!
//!     {"id":"req-1","type":"response","command":"get_state","success":true,"data":{…}}
//!     {"id":"req-3","type":"response","command":"set_model","success":false,"error":"…"}
//!     {"type":"response","command":"parse","success":false,"error":"Failed to parse command: …"}
//!
//! The helpers are `success(id, command, data)` and `error(id, command, message)`; `id` is the
//! command's own id, omitted when the command carried none, and `data` is the command's payload
//! (absent when the command has none). The field order above is the order those helpers build.
//!
//! pz's own protocol answers `{"type":"rpc_ack",…}` / `{"type":"rpc_error",…}` with the payload
//! flattened beside `cmd`. Native runs keep that shape; a Pi-profile run answers with Pi's.
//!
//! Three commands answer with a payload of their own: `prompt`, `steer` and `follow_up` report
//! `data.disposition` (`core/agent-session.js:1637-1693`), the value in `Disposition` below.
const std = @import("std");
const iog = @import("iog");

/// The disposition a `prompt`, `steer` or `follow_up` reports, `data.disposition` of its
/// response (`core/agent-session.js:1637-1693`, `dist/modes/rpc/rpc-mode.js:300-325`):
///
///  * `started` - the prompt began a run (`_startRun`, answered at preflight);
///  * `queued`  - the message joined the steering or follow-up queue (`_queueUserInput`);
///  * `handled` - an extension command or an input handler consumed the prompt, so no run began.
///
/// pz's rpc mode has no extension commands and no input handlers, so `handled` has no producer
/// there yet; it is part of the vocabulary because Pi answers with it.
pub const Disposition = enum {
    started,
    queued,
    handled,

    pub fn text(self: Disposition) []const u8 {
        return @tagName(self);
    }
};

/// `core/agent-session.js:1667-1669`: a prompt that arrives while the agent runs is refused
/// unless it names a `streamingBehavior`.
pub const streaming_behavior_required =
    "Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message.";

pub const Responder = struct {
    alloc: std.mem.Allocator,
    out: *std.Io.Writer,
    /// A Pi-profile run answers in Pi's record shape; a native run keeps pz's.
    pi: bool,
    mutex: ?*std.Io.Mutex = null,

    /// A Pi notification has no response envelope or request ID. The caller
    /// reserves the output lock for the lifetime of the borrowed text.
    pub fn queueUpdate(self: Responder, steering: []const []const u8, follow_up: []const []const u8) !void {
        if (!self.pi) return;
        if (self.mutex) |mu| mu.lockUncancelable(iog.get());
        defer if (self.mutex) |mu| mu.unlock(iog.get());
        var js: std.json.Stringify = .{ .writer = self.out, .options = .{} };
        try @import("../core/tools/pi_args.zig").writeProjected(&js, .{ .type = "queue_update", .steering = steering, .followUp = follow_up });
        try self.finish();
    }

    pub fn bashUpdate(self: Responder, id: ?[]const u8, delta: []const u8) !void {
        if (self.mutex) |mu| mu.lockUncancelable(iog.get());
        defer if (self.mutex) |mu| mu.unlock(iog.get());
        var js: std.json.Stringify = .{ .writer = self.out, .options = .{ .emit_null_optional_fields = false } };
        try @import("../core/tools/pi_args.zig").writeProjected(&js, .{ .type = "bash_execution_update", .id = id, .delta = delta });
        try self.finish();
    }

    /// `success(id, command, data)`. `data` is a struct literal (flattened for pz's record,
    /// nested under `data` for Pi's); `{}` means the command has no payload.
    pub fn ok(self: Responder, id: ?[]const u8, command: []const u8, data: anytype) !void {
        if (self.mutex) |mu| mu.lockUncancelable(iog.get());
        defer if (self.mutex) |mu| mu.unlock(iog.get());
        _ = self.alloc;
        const fields = if (@TypeOf(data) == @TypeOf(null)) &.{} else @typeInfo(@TypeOf(data)).@"struct".field_names;
        var js: std.json.Stringify = .{ .writer = self.out, .options = .{ .emit_null_optional_fields = !self.pi } };
        try js.beginObject();
        if (self.pi) {
            // `rpc-mode.js:31-37`: {id, type, command, success, data}.
            if (id) |value| {
                try js.objectField("id");
                try @import("../core/tools/pi_args.zig").writeProjected(&js, value);
            }
            try js.objectField("type");
            try js.write("response");
            try js.objectField("command");
            try js.write(command);
            try js.objectField("success");
            try js.write(true);
            if (@TypeOf(data) == @TypeOf(null) or fields.len != 0) {
                try js.objectField("data");
                // Pi session entries may contain escaped lone UTF-16 units.
                try @import("../core/tools/pi_args.zig").writeProjected(&js, data);
            }
        } else {
            try js.objectField("type");
            try js.write("rpc_ack");
            if (id) |value| {
                try js.objectField("id");
                try js.write(value);
            }
            try js.objectField("cmd");
            try js.write(command);
            inline for (fields) |field_name| {
                try js.objectField(field_name);
                try js.write(@field(data, field_name));
            }
        }
        try js.endObject();
        try self.finish();
    }

    /// `error(id, command, message)`. A record whose command is unknown passes null: pz's record
    /// then omits `cmd`, and Pi's names the `parse` command (`rpc-mode.js:510-517`).
    pub fn fail(self: Responder, id: ?[]const u8, command: ?[]const u8, message: []const u8) !void {
        if (self.mutex) |mu| mu.lockUncancelable(iog.get());
        defer if (self.mutex) |mu| mu.unlock(iog.get());
        var js: std.json.Stringify = .{ .writer = self.out, .options = .{} };
        try js.beginObject();
        if (self.pi) {
            if (id) |value| {
                try js.objectField("id");
                try @import("../core/tools/pi_args.zig").writeProjected(&js, value);
            }
            try js.objectField("type");
            try js.write("response");
            try js.objectField("command");
            try js.write(command orelse "parse");
            try js.objectField("success");
            try js.write(false);
            try js.objectField("error");
            try @import("../core/tools/pi_args.zig").writeProjected(&js, message);
        } else {
            try js.objectField("type");
            try js.write("rpc_error");
            if (id) |value| {
                try js.objectField("id");
                try js.write(value);
            }
            if (command) |value| {
                try js.objectField("cmd");
                try js.write(value);
            }
            try js.objectField("msg");
            try js.write(message);
        }
        try js.endObject();
        try self.finish();
    }

    /// A record that names no command because the stdin line did not parse
    /// (`rpc-mode.js:510-517`: `error(undefined, "parse", …)`).
    pub fn failNoCommand(self: Responder, message: []const u8) !void {
        if (!self.pi) return self.fail(null, null, message);
        const prettied = try std.fmt.allocPrint(self.alloc, "Failed to parse command: {s}", .{message});
        defer self.alloc.free(prettied);
        return self.fail(null, null, prettied);
    }

    fn finish(self: Responder) !void {
        try self.out.writeAll("\n");
        try self.out.flush();
    }
};

const testing = std.testing;

test "PZZ RPC queue snapshots are Pi-only and carry no request id" {
    const a = testing.allocator;
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    var stream: Responder = .{ .alloc = a, .out = &out.writer, .pi = false };
    try stream.queueUpdate(&.{"draft"}, &.{});
    try testing.expectEqual(@as(usize, 0), out.written().len);
    stream.pi = true;
    try stream.queueUpdate(&.{"draft"}, &.{ "first", "second" });
    try testing.expectEqualStrings(
        \\{"type":"queue_update","steering":["draft"],"followUp":["first","second"]}
        \\
    , out.written());
}

test "PI140-P52-rpc-disposition unit: Pi's disposition payload" {
    // `rpc-mode.js:307-325`: `success(id, "prompt", { disposition })`, and the same payload for
    // `steer` and `follow_up`. The three values are Pi's (`core/agent-session.js:1637-1693`).
    const alloc = testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    const pi: Responder = .{ .alloc = alloc, .out = &buf.writer, .pi = true };
    try pi.ok("1", "prompt", .{ .disposition = Disposition.started.text() });
    try pi.ok("2", "prompt", .{ .disposition = Disposition.queued.text() });
    try pi.ok("3", "steer", .{ .disposition = Disposition.queued.text() });
    try pi.ok("4", "follow_up", .{ .disposition = Disposition.queued.text() });
    try pi.ok("5", "prompt", .{ .disposition = Disposition.handled.text() });
    try pi.fail("6", "prompt", streaming_behavior_required);
    try testing.expectEqualStrings(
        \\{"id":"1","type":"response","command":"prompt","success":true,"data":{"disposition":"started"}}
        \\{"id":"2","type":"response","command":"prompt","success":true,"data":{"disposition":"queued"}}
        \\{"id":"3","type":"response","command":"steer","success":true,"data":{"disposition":"queued"}}
        \\{"id":"4","type":"response","command":"follow_up","success":true,"data":{"disposition":"queued"}}
        \\{"id":"5","type":"response","command":"prompt","success":true,"data":{"disposition":"handled"}}
        \\{"id":"6","type":"response","command":"prompt","success":false,"error":"Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message."}
        \\
    , buf.written());
    try testing.expectEqualStrings("started", Disposition.started.text());
    try testing.expectEqualStrings("queued", Disposition.queued.text());
    try testing.expectEqualStrings("handled", Disposition.handled.text());
}

test "PI140-P54-rpc-records unit: Pi's response records and pz's own records" {
    const alloc = testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();

    const pi: Responder = .{ .alloc = alloc, .out = &buf.writer, .pi = true };
    try pi.ok("1", "prompt", .{ .disposition = "started" });
    try pi.ok(null, "get_state", .{});
    try pi.fail("3", "set_model", "Model not found: invalid/model");
    try pi.failNoCommand("Unexpected token 'x'");
    try testing.expectEqualStrings(
        \\{"id":"1","type":"response","command":"prompt","success":true,"data":{"disposition":"started"}}
        \\{"type":"response","command":"get_state","success":true}
        \\{"id":"3","type":"response","command":"set_model","success":false,"error":"Model not found: invalid/model"}
        \\{"type":"response","command":"parse","success":false,"error":"Failed to parse command: Unexpected token 'x'"}
        \\
    , buf.written());

    // The native protocol is unchanged: pz's own records, payload flattened beside `cmd`.
    var native_buf: std.Io.Writer.Allocating = .init(alloc);
    defer native_buf.deinit();
    const native: Responder = .{ .alloc = alloc, .out = &native_buf.writer, .pi = false };
    try native.ok("1", "model", .{ .model = "m2", .provider = "p2" });
    try native.ok("2", "prompt", .{});
    try native.fail("3", "prompt", "missing prompt text");
    try native.failNoCommand("invalid JSON request payload");
    try testing.expectEqualStrings(
        \\{"type":"rpc_ack","id":"1","cmd":"model","model":"m2","provider":"p2"}
        \\{"type":"rpc_ack","id":"2","cmd":"prompt"}
        \\{"type":"rpc_error","id":"3","cmd":"prompt","msg":"missing prompt text"}
        \\{"type":"rpc_error","msg":"invalid JSON request payload"}
        \\
    , native_buf.written());
}
