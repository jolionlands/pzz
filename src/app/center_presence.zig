//! Cross-process presence for interactive PZ sessions. The OS releases ownership
//! on exit, even after a crash. Separate lock and publication directories keep
//! the dashboard scan proportional to live sessions, not session history.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const wezterm_focus = @import("wezterm_focus.zig");
const session_path = @import("../core/session/path.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
pub const Key = [64]u8;
pub const QuestionId = [16]u8;

pub const State = enum { ready, working, needs_you };

pub const RequestClock = @import("../core/providers/deadline.zig").RequestClock;
pub const Phase = enum { waiting, streaming, tool, retry, memory };
pub const Outcome = enum { aborted, timeout };

pub const Record = struct {
    phase: ?Phase = null,
    limit: ?RequestClock.Limit = null,
    last_outcome: ?Outcome = null,
    activity_ms: ?i64 = null,
    session_dir: []const u8,
    project: []const u8,
    sid: []const u8,
    state: State,
    pid: u32,
    title: []const u8 = "",
    terminal_title: []const u8 = "",
    wezterm: ?wezterm_focus.Target = null,
    window: u64 = 0,
    window_pid: u32 = 0,
    question_id: ?QuestionId = null,
};

pub fn currentPid() u32 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}

fn validSid(sid: []const u8) bool {
    if (builtin.os.tag == .windows and !std.unicode.wtf8ValidateSlice(sid)) return false;
    session_path.validateSid(sid) catch return false;
    for (sid) |ch| if (std.ascii.isControl(ch)) return false;
    return true;
}

fn foldWindows(cp: u21) u21 {
    if (cp == '/') return '\\';
    return if (cp <= std.math.maxInt(u16)) std.os.windows.toUpperWtf16(@intCast(cp)) else cp;
}

pub fn samePathText(left: []const u8, right: []const u8) bool {
    if (std.mem.eql(u8, left, right)) return true;
    if (builtin.os.tag != .windows) return false;
    var a = (std.unicode.Wtf8View.init(std.mem.trimEnd(u8, left, "/\\")) catch return false).iterator();
    var b = (std.unicode.Wtf8View.init(std.mem.trimEnd(u8, right, "/\\")) catch return false).iterator();
    while (a.nextCodepoint()) |cp| {
        if (foldWindows(cp) != foldWindows(b.nextCodepoint() orelse return false)) return false;
    }
    return b.nextCodepoint() == null;
}

pub fn keyFor(dir: []const u8, sid: []const u8) Key {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ dir, sid }) |part| {
        if (builtin.os.tag == .windows) {
            var it = std.unicode.Wtf8View.initUnchecked(std.mem.trimEnd(u8, part, "/\\")).iterator();
            while (it.nextCodepoint()) |cp| {
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, foldWindows(cp), .little);
                hash.update(&bytes);
            }
        } else hash.update(part);
        hash.update(&.{0});
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

const private_dir: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
pub const private_file: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

pub const Lease = struct {
    published_bytes: u64 = 0,
    last_progress_ms: i64 = 0,
    request_start: u64 = 0,
    allocator: Allocator,
    active: Dir,
    locks: Dir,
    lock: std.Io.File,
    key: Key,
    record: Record,

    pub fn acquire(a: Allocator, root: []const u8, dir: []const u8, sid: []const u8, state: State) !Lease {
        const project = try iog.realpathAlloc(a, iog.cwd(), ".");
        defer a.free(project);
        return acquireForProject(a, root, dir, sid, state, project);
    }

    pub fn acquireForProject(a: Allocator, root: []const u8, dir: []const u8, sid: []const u8, state: State, project: []const u8) !Lease {
        if (!validSid(sid)) return error.InvalidSessionId;
        const io = iog.get();
        // Fresh sessions may not have a JSONL or a session directory yet.
        var store = try iog.cwd().createDirPathOpen(io, dir, .{ .permissions = private_dir });
        defer store.close(io);
        const session_dir = try iog.realpathAlloc(a, store, ".");
        errdefer a.free(session_dir);
        const project_copy = try a.dupe(u8, project);
        errdefer a.free(project_copy);
        const sid_copy = try a.dupe(u8, sid);
        errdefer a.free(sid_copy);

        var registry = try iog.cwd().createDirPathOpen(io, root, .{ .permissions = private_dir });
        defer registry.close(io);
        var locks = try registry.createDirPathOpen(io, "locks", .{ .permissions = private_dir });
        errdefer locks.close(io);
        var active = try registry.createDirPathOpen(io, "active", .{ .permissions = private_dir });
        errdefer active.close(io);

        const key = keyFor(session_dir, sid);
        const lock = locks.createFile(io, &key, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_file,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.AlreadyOwned,
            else => return err,
        };
        errdefer lock.close(io);
        var lease: Lease = .{ .allocator = a, .active = active, .locks = locks, .lock = lock, .key = key, .record = .{
            .session_dir = session_dir,
            .project = project_copy,
            .sid = sid_copy,
            .state = state,
            .pid = currentPid(),
        } };
        if (builtin.os.tag == .windows) {
            if (Windows.currentConsole()) |console| {
                lease.record.window = @intFromPtr(console.wnd);
                lease.record.window_pid = console.pid;
            } else lease.record.wezterm = wezterm_focus.capture();
        }
        const gate = try questionGate(locks, key);
        defer gate.close(io);
        try clearQuestion(active, key);
        try lease.publish(lease.record);
        return lease;
    }

    fn publish(self: *Lease, record: Record) !void {
        const io = iog.get();
        const json = try std.json.Stringify.valueAlloc(self.allocator, record, .{});
        defer self.allocator.free(json);
        var atomic = try self.active.createFileAtomic(io, &self.key, .{ .replace = true, .permissions = private_file });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, json);
        try atomic.replace(io);
    }

    /// Only real transitions or new bytes advance activity. Limit publication
    /// during a stream to one write per second, even at high token rates.
    pub fn progress(self: *Lease, state: State, phase: ?Phase, request: u64, bytes: u64, outcome: ?Outcome, limit: ?RequestClock.Limit, now: i64) !void {
        return self.progressAt(state, phase, request, bytes, outcome, limit, now, RequestClock.now());
    }

    fn progressAt(self: *Lease, state: State, phase: ?Phase, request: u64, bytes: u64, outcome: ?Outcome, limit: ?RequestClock.Limit, now: i64, awake: i64) !void {
        var record = self.record;
        const next = if (state == .working and (phase == .waiting or phase == .streaming)) limit else null;
        if (state == record.state and phase == record.phase and request == self.request_start and outcome == null) {
            const active = phase == .streaming and bytes != self.published_bytes;
            if (!active and std.meta.eql(record.limit, next)) return;
            // Publish the first deadline immediately. Coalesce subsequent
            // socket reads with the streaming progress update.
            if ((record.limit != null or next == null) and awake -| self.last_progress_ms < 1000) return;
        }
        record.limit = next;
        record.phase = phase;
        record.state = state;
        record.activity_ms = now;
        if (outcome) |result| record.last_outcome = result;
        try self.publish(record);
        self.record = record;
        self.last_progress_ms = awake;
        self.published_bytes = bytes;
        self.request_start = request;
    }

    pub fn setName(self: *Lease, name: []const u8) !void {
        if (std.mem.eql(u8, name, self.record.title)) return;
        const copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(copy);
        var record = self.record;
        record.title = copy;
        try self.publish(record);
        self.allocator.free(self.record.title);
        self.record = record;
    }

    pub fn update(self: *Lease, state: State) !void {
        if (self.record.state == state) return;
        var record = self.record;
        record.state = state;
        record.phase = null;
        record.limit = null;
        record.activity_ms = iog.unixMilli();
        try self.publish(record);
        self.record = record;
    }

    pub fn setQuestion(self: *Lease, id: ?QuestionId) !void {
        var record = self.record;
        record.question_id = id;
        if (id != null) record.state = .needs_you;
        record.phase = null;
        record.limit = null;
        record.activity_ms = iog.unixMilli();
        try self.publish(record);
        self.record = record;
    }

    pub fn setTerminalTitle(self: *Lease, title: []const u8) !void {
        if (std.mem.eql(u8, self.record.terminal_title, title)) return;
        const copy = try self.allocator.dupe(u8, title);
        errdefer self.allocator.free(copy);
        var record = self.record;
        record.terminal_title = copy;
        try self.publish(record);
        self.allocator.free(self.record.terminal_title);
        self.record = record;
    }

    pub fn deinit(self: *Lease) void {
        // A failed unlink leaves a stale publication. The scanner removes it
        // once the OS lock below is released, including after abnormal exit.
        defer self.release();
        if (self.record.question_id != null) {
            const guard = questionGate(self.locks, self.key) catch return;
            defer guard.close(iog.get());
            clearQuestion(self.active, self.key) catch return;
        }
        self.active.deleteFile(iog.get(), &self.key) catch {};
    }

    fn release(self: *Lease) void {
        self.active.close(iog.get());
        self.locks.close(iog.get());
        self.lock.close(iog.get());
        self.allocator.free(self.record.project);
        self.allocator.free(self.record.session_dir);
        self.allocator.free(self.record.sid);
        self.allocator.free(self.record.title);
        self.allocator.free(self.record.terminal_title);
        self.* = undefined;
    }
};

/// Returns data allocated in the caller's scratch arena. A stale publication is
/// removed while holding its lock, so a concurrent replacement cannot be lost.
pub fn scan(arena: Allocator, root: []const u8) ![]Record {
    const io = iog.get();
    var registry = iog.cwd().openDir(io, root, .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer registry.close(io);
    var active = registry.openDir(io, "active", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer active.close(io);
    var locks = try registry.openDir(io, "locks", .{});
    defer locks.close(io);
    var rows: std.ArrayList(Record) = .empty;
    var it = active.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or entry.name.len != @sizeOf(Key)) continue;
        for (entry.name) |ch| {
            if (!std.ascii.isHex(ch)) break;
        } else {
            if (try readLive(arena, active, locks, entry.name)) |record| try rows.append(arena, record);
        }
    }
    return rows.toOwnedSlice(arena);
}

fn readLive(arena: Allocator, active: Dir, locks: Dir, name: []const u8) !?Record {
    const io = iog.get();
    if (locks.openFile(io, name, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true })) |lock| {
        defer lock.close(io);
        const key: Key = name[0..@sizeOf(Key)].*;
        const gate = try questionGate(locks, key);
        defer gate.close(io);
        try clearQuestion(active, key);
        active.deleteFile(io, name) catch |err| if (err != error.FileNotFound) return err;
        return null;
    } else |err| switch (err) {
        error.WouldBlock => {},
        error.FileNotFound => return null,
        else => return err,
    }
    const bytes = active.readFileAlloc(io, name, arena, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return null,
        else => return err,
    };
    const record = std.json.parseFromSliceLeaky(Record, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (!validSid(record.sid) or !std.fs.path.isAbsolute(record.session_dir) or
        !std.fs.path.isAbsolute(record.project) or !std.mem.eql(u8, name, &keyFor(record.session_dir, record.sid))) return null;
    return record;
}

/// Serialize mutations of the ephemeral question files across local PZ processes.
pub fn questionGate(locks: Dir, key: Key) !std.Io.File {
    return locks.createFile(iog.get(), key ++ ".gate", .{ .truncate = false, .lock = .exclusive, .permissions = private_file });
}

pub fn clearQuestion(active: Dir, key: Key) !void {
    for ([_][]const u8{ key ++ ".ask", key ++ ".answer" }) |name|
        active.deleteFile(iog.get(), name) catch |err| if (err != error.FileNotFound) return err;
}

/// Caller holds the question gate. A vacant lease means the owner has exited.
pub fn currentQuestion(a: Allocator, active: Dir, locks: Dir, key: Key, id: QuestionId, pid: u32) !bool {
    if (locks.openFile(iog.get(), &key, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true })) |lock| {
        lock.close(iog.get());
        return false;
    } else |err| switch (err) {
        error.WouldBlock => {},
        error.FileNotFound => return false,
        else => return err,
    }
    const bytes = active.readFileAlloc(iog.get(), &key, a, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(Record, a, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const r = parsed.value;
    return r.state == .needs_you and r.pid == pid and
        std.mem.eql(u8, &(r.question_id orelse return false), &id);
}

/// A mux owner supplies an exact pane. Legacy consoles can identify their
/// visible window; other ConPTY hosts only expose a hidden message window.
pub fn activate(alloc: Allocator, record: Record) bool {
    if (builtin.os.tag != .windows) return false;
    return switch (focusHost(record, record.wezterm != null and Windows.currentConsole() != null)) {
        .console => Windows.activate(record),
        .wezterm => wezterm_focus.activate(alloc, record.wezterm.?),
        .unknown => false,
    };
}

const FocusHost = enum { console, wezterm, unknown };

fn focusHost(record: Record, caller_has_console: bool) FocusHost {
    if (record.window != 0 and record.window_pid != 0) return .console;
    if (!caller_has_console and record.wezterm != null) return .wezterm;
    return .unknown;
}

const Windows = struct {
    extern "kernel32" fn GetConsoleWindow() callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn LoadLibraryA([*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;

    fn resolve(lib: *anyopaque, comptime T: type, name: [*:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(lib, name) orelse return null));
    }

    fn windowPid(lib: *anyopaque, wnd: *anyopaque) ?u32 {
        const visible = resolve(lib, *const fn (*anyopaque) callconv(.winapi) c_int, "IsWindowVisible") orelse return null;
        if (visible(wnd) == 0) return null;
        const getClass = resolve(lib, *const fn (*anyopaque, [*]u8, c_int) callconv(.winapi) c_int, "GetClassNameA") orelse return null;
        var name: [64]u8 = undefined;
        const len = getClass(wnd, &name, name.len);
        if (len <= 0 or !std.mem.eql(u8, name[0..@intCast(len)], "ConsoleWindowClass")) return null;
        const getPid = resolve(lib, *const fn (*anyopaque, *u32) callconv(.winapi) u32, "GetWindowThreadProcessId") orelse return null;
        var pid: u32 = 0;
        if (getPid(wnd, &pid) == 0 or pid == 0) return null;
        return pid;
    }

    const Console = struct { wnd: *anyopaque, pid: u32 };

    fn currentConsole() ?Console {
        const wnd = GetConsoleWindow() orelse return null;
        const lib = LoadLibraryA("user32.dll") orelse return null;
        defer _ = FreeLibrary(lib);
        return .{ .wnd = wnd, .pid = windowPid(lib, wnd) orelse return null };
    }

    fn activate(record: Record) bool {
        if (record.window == 0 or record.window > std.math.maxInt(usize) or record.window_pid == 0) return false;
        const wnd: *anyopaque = @ptrFromInt(@as(usize, @intCast(record.window)));
        const lib = LoadLibraryA("user32.dll") orelse return false;
        defer _ = FreeLibrary(lib);
        if ((windowPid(lib, wnd) orelse return false) != record.window_pid) return false;
        const focus = resolve(lib, *const fn (*anyopaque) callconv(.winapi) c_int, "SetForegroundWindow") orelse return false;
        return focus(wnd) != 0;
    }
};

test "exclusive ownership, independent projects, atomic updates and crash cleanup" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const other = try std.fs.path.join(a, &.{ root, "other" });
    defer a.free(other);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();

    var first = try Lease.acquire(a, root, root, "one", .ready);
    var held = true;
    defer if (held) first.deinit();
    try std.testing.expectError(error.AlreadyOwned, Lease.acquire(a, root, root, "one", .working));
    if (builtin.os.tag == .windows) try std.testing.expectError(error.AlreadyOwned, Lease.acquire(a, root, root, "ONE", .working));
    var second = try Lease.acquireForProject(a, root, other, "one", .needs_you, other);
    defer second.deinit();
    try first.update(.working);
    const rows = try scan(arena.allocator(), root);
    try std.testing.expectEqual(2, rows.len);
    for (rows) |row| {
        try std.testing.expectEqual(currentPid(), row.pid);
        try std.testing.expectEqual(if (std.mem.eql(u8, row.session_dir, first.record.session_dir)) State.working else State.needs_you, row.state);
    }
    // OS process death closes the lease but leaves its last publication.
    const crashed = first.key;
    try first.active.writeFile(iog.get(), .{ .sub_path = crashed ++ ".ask", .data = "private question" });
    try first.active.writeFile(iog.get(), .{ .sub_path = crashed ++ ".answer", .data = "private answer" });
    first.release();
    held = false;
    const remaining = try scan(arena.allocator(), root);
    try std.testing.expectEqual(1, remaining.len);
    try std.testing.expectError(error.FileNotFound, second.active.access(iog.get(), crashed ++ ".ask", .{}));
    try std.testing.expectError(error.FileNotFound, second.active.access(iog.get(), crashed ++ ".answer", .{}));
    var recovered = try Lease.acquire(a, root, root, "one", .ready);
    defer recovered.deinit();
    try std.testing.expectEqual(2, (try scan(arena.allocator(), root)).len);
}

test "missing registry and non-addressable terminal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try std.testing.expectEqual(0, (try scan(a, root)).len);
    try std.testing.expect(!activate(a, .{ .session_dir = root, .project = root, .sid = "one", .state = .ready, .pid = currentPid() }));
}

test "PZZ peer timeout survives discovery, coalesces reads and clears outside a request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    var lease = try Lease.acquire(a, root, root, "timed", .ready);
    defer lease.deinit();
    const first = RequestClock.Limit{ .until_ms = 10001, .idle = true };
    const extended = RequestClock.Limit{ .until_ms = 11300, .idle = true };
    try lease.progressAt(.working, .waiting, 1, 0, null, null, 1000, 1000);
    try lease.progressAt(.working, .waiting, 1, 0, null, first, 1010, 1010);
    try std.testing.expectEqual(first.until_ms, lease.record.limit.?.until_ms);
    try std.testing.expect(lease.record.limit.?.idle);
    try lease.progressAt(.working, .streaming, 1, 3, null, first, 1200, 1200);
    try lease.progressAt(.working, .streaming, 1, 4, null, extended, 1400, 1400);
    try std.testing.expectEqual(first.until_ms, lease.record.limit.?.until_ms);
    try std.testing.expect(lease.record.limit.?.idle);
    try lease.progressAt(.working, .streaming, 1, 6, null, extended, -298000, 2200);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const live = try scan(arena.allocator(), root);
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqual(@as(i64, -298000), live[0].activity_ms.?);
    try std.testing.expectEqual(extended.until_ms, live[0].limit.?.until_ms);
    try std.testing.expect(live[0].limit.?.idle);
    try lease.progressAt(.working, .tool, 0, 6, null, extended, 2300, 2300);
    try std.testing.expect(lease.record.limit == null);
    try lease.progressAt(.working, .waiting, 2500, 0, null, first, 2500, 2500);
    try lease.update(.needs_you);
    try std.testing.expect(lease.record.limit == null);
    try lease.progressAt(.working, .waiting, 2700, 0, null, extended, 2700, 2700);
    try lease.progressAt(.ready, null, 0, 0, .timeout, extended, 2800, 2800);
    const finished = try scan(arena.allocator(), root);
    try std.testing.expect(finished[0].limit == null);
    try std.testing.expect(finished[0].last_outcome == .timeout);
}

test "presence keeps prior records readable and owns the published terminal title" {
    const a = std.testing.allocator;
    const old = try std.json.parseFromSlice(Record, a,
        \\{"session_dir":"/s","project":"/p","sid":"one","state":"ready","pid":1}
    , .{});
    defer old.deinit();
    try std.testing.expect(old.value.wezterm == null);
    try std.testing.expect(old.value.limit == null);
    try std.testing.expectEqual(@as(usize, 0), old.value.terminal_title.len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    var lease = try Lease.acquire(a, root, root, "named", .working);
    defer lease.deinit();
    var title = "PZ editor".*;
    try lease.setTerminalTitle(&title);
    title[0] = 'X';
    try lease.update(.ready);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const rows = try scan(arena.allocator(), root);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("PZ editor", rows[0].terminal_title);
    try lease.setTerminalTitle("");
    try std.testing.expectEqual(@as(usize, 0), lease.record.terminal_title.len);
}

test "dedicated consoles take precedence over inherited WezTerm identity" {
    var record: Record = .{
        .session_dir = "dir",
        .project = "project",
        .sid = "one",
        .state = .ready,
        .pid = 1,
        .window = 1,
        .window_pid = 2,
        .wezterm = .{ .pane = 3, .mux = @splat('0') },
    };
    try std.testing.expectEqual(FocusHost.console, focusHost(record, false));
    try std.testing.expectEqual(FocusHost.console, focusHost(record, true));
    record.window = 0;
    try std.testing.expectEqual(FocusHost.unknown, focusHost(record, true));
    try std.testing.expectEqual(FocusHost.wezterm, focusHost(record, false));
}

test "exclusive ownership follows Windows Unicode filename comparison" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    var lease = try Lease.acquire(a, root, root, "\u{c9}cho", .ready);
    defer lease.deinit();
    try std.testing.expectError(error.AlreadyOwned, Lease.acquire(a, root, root, "\u{e9}cho", .working));
    try std.testing.expect(samePathText("C:/\u{c9}cho/", "c:\\\u{e9}CHO"));
}
