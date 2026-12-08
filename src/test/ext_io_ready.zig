//! Typed reads for the extension process fixtures' loopback readiness gates.
const std = @import("std");
const iog = @import("iog");

pub fn read(reader: *std.Io.net.Stream.Reader, bytes: []u8) !void {
    reader.interface.readSliceAll(bytes) catch |err| {
        // Io.Reader erases socket errors (including cancellation) to ReadFailed.
        // Inspect the concrete cause while the Stream.Reader is still alive.
        return if (err == error.ReadFailed) reader.err orelse err else err;
    };
}

pub fn peerClosed(err: anyerror) bool {
    return switch (err) {
        error.EndOfStream, error.ConnectionResetByPeer => true,
        else => false,
    };
}

pub fn waitClosed(reader: *std.Io.net.Stream.Reader) !void {
    var byte: [1]u8 = undefined;
    if (read(reader, &byte)) |_| {
        return error.UnexpectedTailRelease;
    } else |err| if (!peerClosed(err)) return err;
}

const ReadError = @typeInfo(@FieldType(std.Io.net.Stream.Reader, "err")).optional.child;
const OperateResult = @typeInfo(@typeInfo(@FieldType(std.Io.VTable, "operate")).pointer.child).@"fn".return_type.?;
const Probe = struct {
    native_io: std.Io,
    failure: ?ReadError,
    calls: u32 = 0,
    fn operate(raw: ?*anyopaque, operation: std.Io.Operation) OperateResult {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (operation == .net_read) {
            self.calls += 1;
            if (self.failure) |err| return .{ .net_read = switch (err) {
                error.Canceled => return error.Canceled,
                else => |failure| failure,
            } };
        }
        return self.native_io.vtable.operate(self.native_io.userdata, operation);
    }
};
fn injected(failure: ?ReadError, closing: bool) !void {
    const native_io = iog.get();
    var server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(native_io, .{});
    defer server.deinit(native_io);
    const accepted = blk: {
        const connection = try server.socket.address.connect(native_io, .{ .mode = .stream });
        defer connection.close(native_io);
        break :blk try server.accept(native_io);
    };
    defer accepted.close(native_io);
    var probe: Probe = .{ .native_io = native_io, .failure = failure };
    var vtable = native_io.vtable.*;
    vtable.operate = Probe.operate;
    const fake_io: std.Io = .{ .userdata = &probe, .vtable = &vtable };
    var buffer: [1]u8 = undefined;
    var reader = accepted.reader(fake_io, &buffer);
    var byte: [1]u8 = undefined;
    const result = if (closing) waitClosed(&reader) else read(&reader, &byte);
    try std.testing.expectEqual(@as(u32, 1), probe.calls);
    return result;
}
test "EHIO R5 readiness unwraps concrete socket reset and cancellation" {
    try std.testing.expectError(error.ConnectionResetByPeer, injected(error.ConnectionResetByPeer, false));
    try std.testing.expectError(error.Canceled, injected(error.Canceled, false));
}
test "EHIO R5 readiness tail accepts only EOF or peer reset" {
    try injected(null, true);
    try injected(error.ConnectionResetByPeer, true);
}
test "EHIO R5 readiness keeps unrelated socket failures" {
    try std.testing.expectError(error.SystemResources, injected(error.SystemResources, false));
    try std.testing.expectError(error.SystemResources, injected(error.SystemResources, true));
    try std.testing.expectError(error.Canceled, injected(error.Canceled, true));
}
