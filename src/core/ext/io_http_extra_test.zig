const std = @import("std");
const iog = @import("iog");
const io = @import("io.zig");
const mock = @import("../../test/http_mock.zig");
const alloc = std.testing.allocator;
const builtin = @import("builtin");

test "EHIO Http sends a real GET to the selected loopback proxy" {
    var server = try Proxy.init();
    defer server.server.deinit(iog.get());
    var task = try server.start();
    defer task.finish();
    const proxy = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{server.server.socket.address.getPort()});
    defer alloc.free(proxy);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HTTP_PROXY", proxy);
    const reply = try (io.Ports{}).fetch(alloc, .{ .url = "http://127.0.0.2:81/through", .env = &env, .deadline_ms = 1000 });
    defer reply.deinit(alloc);
    try std.testing.expectEqualStrings("proxied", reply.body);
    server.finished.waitUncancelable(iog.get());
    try Proxy.join(&task);
    try Proxy.join(&task);
}

// std's proxy transport uses CONNECT even for cleartext HTTP. Respond to the
// tunnel handshake and the request on the same socket, never forward off-host.
const Proxy = struct {
    server: std.Io.net.Server,
    accepting: std.Io.Event = .unset,
    finished: std.Io.Event = .unset,
    worker_id: std.Thread.Id = 0,
    fn init() !@This() {
        return .{ .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }) };
    }
    fn run(self: *@This()) anyerror!void {
        const outcome = self.serve();
        self.finished.set(iog.get());
        return outcome;
    }
    const Task = struct {
        future: std.Io.Future(anyerror!void),
        joined: bool = false,
        reported: bool = false,
        outcome: anyerror!void = {},
        fn finish(self: *@This()) void {
            if (self.joined) return;
            // Always join before stack/listener teardown. Store the outcome:
            // cleanup during another error must preserve that primary error.
            self.outcome = self.future.cancel(iog.get());
            self.joined = true;
        }
    };
    fn start(self: *@This()) !Task {
        return .{ .future = try std.Io.concurrent(iog.get(), run, .{self}) };
    }
    fn join(task: *Task) !void {
        task.finish();
        if (task.reported) return;
        task.reported = true;
        task.outcome catch |err| if (err != error.Canceled) return err;
    }
    fn serve(self: *@This()) !void {
        self.worker_id = std.Thread.getCurrentId();
        self.accepting.set(iog.get());
        const conn = try self.server.accept(iog.get());
        defer conn.close(iog.get());
        var rbuf: [4096]u8 = undefined;
        var reader = conn.reader(iog.get(), &rbuf);
        const r = &reader.interface;
        const first = try r.takeDelimiterInclusive('\n');
        if (!std.mem.eql(u8, first, "CONNECT 127.0.0.2:81 HTTP/1.1\r\n")) return error.BadProxyConnect;
        try drainHead(r);
        var wbuf: [256]u8 = undefined;
        var writer = conn.writer(iog.get(), &wbuf);
        try writer.interface.writeAll("HTTP/1.1 200 Connection Established\r\n\r\n");
        try writer.interface.flush();
        const second = try r.takeDelimiterInclusive('\n');
        if (!std.mem.eql(u8, second, "GET /through HTTP/1.1\r\n")) return error.BadProxyTarget;
        try drainHead(r);
        try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nproxied");
        try writer.interface.flush();
    }
    fn drainHead(r: *std.Io.Reader) !void {
        var bytes: usize = 0;
        while (bytes < 4096) {
            const h = try r.takeDelimiterInclusive('\n');
            bytes += h.len;
            if (std.mem.eql(u8, h, "\r\n")) return;
        }
        return error.HeaderTooLarge;
    }
};

pub fn proxyCleanupFixture() !void {
    var server = try Proxy.init();
    defer server.server.deinit(iog.get());
    // The preceding fixture redirected its cleanup connection to a refused
    // address. Cleanup now makes no second connection at all. Start the owned
    // accept task before canceling it; its stack must be joined before return.
    var task = try server.start();
    defer task.finish();
    try blockedAccept(&server, &task);
    try Proxy.join(&task);
    try iog.stdoutWrite("proxy-cleanup joined\n");
}

pub fn proxyErrorFixture() !void {
    const Scenario = struct {
        fn run(primary: bool) !void {
            var server = try Proxy.init();
            defer server.server.deinit(iog.get());
            var task = try server.start();
            defer task.finish();
            const conn = try server.server.socket.address.connect(iog.get(), .{ .mode = .stream });
            defer conn.close(iog.get());
            var buf: [64]u8 = undefined;
            var writer = conn.writer(iog.get(), &buf);
            try writer.interface.writeAll("BAD CONNECT\r\n");
            try writer.interface.flush();
            // The real worker has computed BadProxyConnect before cancellation.
            server.finished.waitUncancelable(iog.get());
            if (primary) return error.PrimaryProxyError;
            Proxy.join(&task) catch |err| {
                // Error ownership is consumed once; another explicit join and
                // the unconditional deferred finish must both be idempotent.
                try Proxy.join(&task);
                return err;
            };
        }
    };
    try std.testing.expectError(error.BadProxyConnect, Scenario.run(false));
    try std.testing.expectError(error.PrimaryProxyError, Scenario.run(true));
    try iog.stdoutWrite("proxy worker error preserved\n");
}

// Test-only OS witnesses, bounded by the parent child watchdog. The listener
// has no clients and the worker performs no other I/O before this accept.
fn acceptStillRunning(server: *Proxy, task: *Proxy.Task) !void {
    if (!server.finished.isSet()) return;
    // A failed accept is not a pending OS operation. Join and consume the
    // cached worker error rather than waiting for the parent's watchdog.
    try Proxy.join(task);
    return error.AcceptCompletedBeforeWitness;
}
fn witnessResult(server: *Proxy, task: *Proxy.Task, result: anyerror!void) !void {
    result catch |e| {
        // Open/read/query may fail after the pre-probe completion check. Prefer
        // the worker's cached failure, but never consume/report it twice when
        // the probe itself already obtained it through acceptStillRunning.
        if (!task.reported) try acceptStillRunning(server, task);
        return e;
    };
}
fn blockedAccept(server: *Proxy, task: *Proxy.Task) !void {
    try witnessResult(server, task, pollAccept(server, task));
}
fn pollAccept(server: *Proxy, task: *Proxy.Task) !void {
    server.accepting.waitUncancelable(iog.get());
    try acceptStillRunning(server, task);
    switch (builtin.os.tag) {
        .linux => {
            var path_buffer: [128]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/task/{d}/syscall", .{server.worker_id});
            while (true) {
                try acceptStillRunning(server, task);
                // proc reports st_size=0 despite providing a syscall record.
                // Read the stream directly rather than caching that size as EOF.
                const file = try iog.cwd().openFile(iog.get(), path, .{});
                defer file.close(iog.get());
                var raw: [512]u8 = undefined;
                const record = try syscallRecord(SyscallStream{ .native_io = iog.get(), .file = file }, &raw);
                var words = std.mem.tokenizeAny(u8, record, " \t\n");
                const first = words.next() orelse return error.EmptySyscallWitness;
                if (std.mem.eql(u8, first, "running") or std.mem.eql(u8, first, "-1")) continue;
                const syscall = try std.fmt.parseInt(usize, first, 10);
                if (syscall != @intFromEnum(std.os.linux.SYS.accept4) and syscall != @intFromEnum(std.os.linux.SYS.accept)) continue;
                const fd = try std.fmt.parseInt(usize, words.next() orelse return error.MissingSyscallArgument, 0);
                if (fd == @as(usize, @intCast(server.server.socket.handle))) {
                    try acceptStillRunning(server, task);
                    return;
                }
            }
        },
        .windows => {
            const handle = AcceptWitness.OpenThread(0x0040, 0, server.worker_id) orelse return error.OpenWitnessThreadFailed;
            defer if (AcceptWitness.CloseHandle(handle) == 0) @panic("CloseWitnessThreadFailed");
            while (true) {
                try acceptStillRunning(server, task);
                var pending: i32 = 0;
                if (AcceptWitness.GetThreadIOPendingFlag(handle, &pending) == 0) return error.QueryPendingAcceptFailed;
                if (pending != 0) {
                    try acceptStillRunning(server, task);
                    return;
                }
                std.atomic.spinLoopHint();
            }
        },
        else => return error.UnsupportedAcceptWitness,
    }
}
const SyscallStream = struct {
    native_io: std.Io,
    file: std.Io.File,
    fn read(self: @This(), data: []u8) !usize {
        return self.file.readStreaming(self.native_io, &.{data});
    }
};
fn syscallRecord(stream: anytype, raw: *[512]u8) ![]const u8 {
    var used: usize = 0;
    var empty_reads: u4 = 0;
    while (used < raw.len) {
        const n = stream.read(raw[used..]) catch |err| switch (err) {
            error.EndOfStream => return error.IncompleteSyscallWitness,
            else => return err,
        };
        if (n == 0) {
            // Streaming zero does not promise EOF. Retry within a fixed
            // no-progress bound, never spin forever on an incomplete record.
            empty_reads += 1;
            if (empty_reads == 8) return error.IncompleteSyscallWitness;
            continue;
        }
        empty_reads = 0;
        const end = used + n; // n is bounded by the supplied destination slice.
        if (std.mem.indexOfScalar(u8, raw[used..end], '\n')) |newline| return raw[0 .. used + newline + 1];
        used = end;
    }
    return error.SyscallWitnessTooLarge;
}
const WitnessReads = struct {
    stream: SyscallStream,
    zero_first: bool = true,
    zero_only: bool = false,
    fn read(self: *@This(), data: []u8) !usize {
        if (self.zero_first or self.zero_only) {
            self.zero_first = false;
            return 0;
        }
        // Delegate the public streaming API, exposing permitted one-byte chunks.
        return self.stream.read(data[0..1]);
    }
};
fn witnessInput(text: []const u8, zero_only: bool, expected_error: ?anyerror) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const native_io = iog.get();
    try tmp.dir.writeFile(native_io, .{ .sub_path = "syscall", .data = text });
    const file = try tmp.dir.openFile(native_io, "syscall", .{});
    defer file.close(native_io);
    var reads: WitnessReads = .{ .stream = .{ .native_io = native_io, .file = file }, .zero_only = zero_only };
    var raw: [512]u8 = undefined;
    const result = syscallRecord(&reads, &raw);
    if (expected_error) |err| try std.testing.expectError(err, result) else {
        try (@import("ohsnap"){}).snap(@src(), text).diff(try result, true);
    }
}
test "EHIO triage syscall witness assembles short and zero streaming reads" {
    try witnessInput("43 0x17 0x0 0x0 0x0 0x0 0x0 0x1 0x2\n", false, null);
}
test "EHIO triage syscall witness rejects incomplete and bounded records" {
    try witnessInput("43 0x", false, error.IncompleteSyscallWitness);
    try witnessInput("", true, error.IncompleteSyscallWitness);
    const large: [513]u8 = @splat('9');
    try witnessInput(&large, false, error.SyscallWitnessTooLarge);
}
const AcceptWitness = struct {
    extern "kernel32" fn OpenThread(u32, i32, u32) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn GetThreadIOPendingFlag(std.os.windows.HANDLE, *i32) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(std.os.windows.HANDLE) callconv(.winapi) i32;
};

pub fn proxyAcceptErrorFixture() !void {
    const Failure = struct {
        fn accept(_: ?*anyopaque, _: std.Io.net.Socket.Handle, _: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
            return error.SystemResources;
        }
    };
    const native_io = iog.get();
    var server = try Proxy.init();
    defer server.server.deinit(native_io);
    var vtable = native_io.vtable.*;
    vtable.netAccept = Failure.accept;
    iog.init(.{ .userdata = native_io.userdata, .vtable = &vtable });
    defer iog.init(native_io);
    var task = try server.start();
    defer task.finish();
    server.finished.waitUncancelable(native_io);
    try blockedAccept(&server, &task);
    return error.CompletedAcceptMisreadAsPending;
}

pub fn proxyWitnessRaceFixture(complete: bool) !void {
    const Race = struct {
        var active: ?*@This() = null;
        native_io: std.Io,
        release: std.Io.Event = .unset,
        entered: std.Io.Event = .unset,
        complete: bool,
        fn accept(_: ?*anyopaque, _: std.Io.net.Socket.Handle, _: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
            const self = active.?;
            self.entered.set(self.native_io);
            try self.release.wait(self.native_io);
            return error.SystemResources;
        }
        fn witness(server: *Proxy, task: *Proxy.Task) !void {
            const self = active.?;
            // The worker is still running at the real pre-probe check.
            try acceptStillRunning(server, task);
            if (self.complete) {
                self.release.set(self.native_io);
                server.finished.waitUncancelable(self.native_io);
            }
            return error.WitnessProbeFailed;
        }
    };
    const native_io = iog.get();
    var race: Race = .{ .native_io = native_io, .complete = complete };
    Race.active = &race;
    defer Race.active = null;
    var server = try Proxy.init();
    defer server.server.deinit(native_io);
    var vtable = native_io.vtable.*;
    vtable.netAccept = Race.accept;
    iog.init(.{ .userdata = native_io.userdata, .vtable = &vtable });
    defer iog.init(native_io);
    var task = try server.start();
    defer task.finish();
    race.entered.waitUncancelable(native_io);
    try witnessResult(&server, &task, Race.witness(&server, &task));
}

const BeforeAccept = struct {
    var active: ?*@This() = null;
    native_io: std.Io,
    entered: std.Io.Event = .unset,
    gate: std.Io.Event = .unset,
    delegated: bool = false,
    fn accept(userdata: ?*anyopaque, socket: std.Io.net.Socket.Handle, options: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
        const self = active.?;
        self.entered.set(self.native_io);
        // A real cancellation point at the backend boundary. This control
        // deliberately never submits the actual native accept operation.
        try self.gate.wait(self.native_io);
        self.delegated = true;
        return self.native_io.vtable.netAccept(userdata, socket, options);
    }
};
pub fn proxyNotStartedFixture() !void {
    const native_io = iog.get();
    var server = try Proxy.init();
    defer server.server.deinit(native_io);
    var gate: BeforeAccept = .{ .native_io = native_io };
    BeforeAccept.active = &gate;
    defer BeforeAccept.active = null;
    var vtable = native_io.vtable.*;
    vtable.netAccept = BeforeAccept.accept;
    iog.init(.{ .userdata = native_io.userdata, .vtable = &vtable });
    defer iog.init(native_io);
    var task = try server.start();
    defer task.finish();
    gate.entered.waitUncancelable(native_io);
    try Proxy.join(&task);
    try std.testing.expect(task.joined and !gate.delegated);
    try std.testing.expectError(error.Canceled, task.outcome);
    try Proxy.join(&task);
    try iog.stdoutWrite("proxy accept not submitted; cancellation joined\n");
}

test "EHIO Http 304 is not a redirect and does not get refused" {
    const resps = [_]mock.Response{.{ .status = "304 Not Modified" }};
    var server = try mock.Server.initSeq(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    defer server.join(thread) catch |err| @panic(@errorName(err));
    const url = try server.urlAlloc(alloc, "/conditional");
    defer alloc.free(url);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const reply = try (io.Ports{}).fetch(alloc, .{ .url = url, .env = &env });
    defer reply.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 304), reply.status);
}

test "EHIO Http rejects invalid header tokens and controls before networking" {
    const bad = [_]std.http.Header{
        .{ .name = "bad name", .value = "secret-not-echoed" },
        .{ .name = "x-header", .value = "bad\x01value" },
        .{ .name = "\x80", .value = "value" },
    };
    for (bad) |header| try std.testing.expectError(error.InvalidHttpInput, (io.Ports{}).fetch(alloc, .{ .url = "http://127.0.0.1:1/", .headers = &.{header} }));
}

test "EHIO Http pre-abort zero deadline and unsupported proxy never fall back to networking" {
    var cancel: io.Cancel = .{};
    cancel.set();
    try std.testing.expectError(error.Canceled, (io.Ports{}).fetch(alloc, .{ .url = "http://127.0.0.1:1/", .cancel = &cancel }));
    try std.testing.expectError(error.DeadlineExceeded, (io.Ports{}).fetch(alloc, .{ .url = "http://127.0.0.1:1/", .deadline_ms = 0 }));
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("ALL_PROXY", "socks5://127.0.0.1:1");
    try std.testing.expectError(error.UnsupportedProxyProtocol, (io.Ports{}).fetch(alloc, .{ .url = "http://127.0.0.1:1/", .env = &env }));
}
