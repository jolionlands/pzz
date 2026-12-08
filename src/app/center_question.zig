//! Short-lived, per-user exchange for ordinary questions belonging to a live terminal.
const std = @import("std");
const iog = @import("iog");
const presence = @import("center_presence.zig");
const Ask = @import("../core/tools.zig").Call.AskArgs;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const limit = 1024 * 1024;

const Result = struct {
    cancelled: bool,
    answers: []const struct { id: []const u8, answer: []const u8, index: usize },
};

fn write(active: Dir, name: []const u8, bytes: []const u8) !void {
    if (bytes.len > limit) return error.QuestionTooLarge;
    var file = try active.createFileAtomic(iog.get(), name, .{ .replace = true, .permissions = presence.private_file });
    defer file.deinit(iog.get());
    try file.file.writeStreamingAll(iog.get(), bytes);
    try file.replace(iog.get());
}

fn validate(a: Allocator, args: Ask, bytes: []const u8) !void {
    if (bytes.len > limit) return error.QuestionTooLarge;
    var parsed = try std.json.parseFromSlice(Result, a, bytes, .{});
    defer parsed.deinit();
    const r = parsed.value;
    if (r.cancelled or r.answers.len != args.questions.len) return error.InvalidAnswer;
    for (r.answers, args.questions) |v, q| {
        if (!std.mem.eql(u8, q.id, v.id)) return error.InvalidAnswer;
        if (v.index < q.options.len) {
            if (!std.mem.eql(u8, v.answer, q.options[v.index].label)) return error.InvalidAnswer;
        } else if (v.index != q.options.len or (!q.allow_other and q.options.len != 0) or
            std.mem.trim(u8, v.answer, " \t\r\n").len == 0) return error.InvalidAnswer;
    }
}

fn hasAnswer(dir: Dir, key: presence.Key) !bool {
    dir.access(iog.get(), key ++ ".answer", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub const Owner = struct {
    lease: *presence.Lease,
    args: Ask,
    open: bool = true,

    pub fn begin(lease: *presence.Lease, args: Ask) !Owner {
        const a = lease.allocator;
        const bytes = try std.json.Stringify.valueAlloc(a, args, .{});
        defer a.free(bytes);
        if (bytes.len > limit) return error.QuestionTooLarge;
        const guard = try presence.questionGate(lease.locks, lease.key);
        defer guard.close(iog.get());
        if (lease.record.question_id != null) return error.QuestionAlreadyOpen;
        try presence.clearQuestion(lease.active, lease.key);
        var id: presence.QuestionId = undefined;
        iog.randomBytes(&id);
        try write(lease.active, lease.key ++ ".ask", bytes);
        errdefer presence.clearQuestion(lease.active, lease.key) catch {};
        try lease.setQuestion(id);
        return .{ .lease = lease, .args = args };
    }

    fn closeLocked(self: *Owner) !void {
        try presence.clearQuestion(self.lease.active, self.lease.key);
        try self.lease.setQuestion(null);
        self.open = false;
    }

    pub fn deinit(self: *Owner) void {
        if (!self.open) return;
        const gate = presence.questionGate(self.lease.locks, self.lease.key) catch return;
        defer gate.close(iog.get());
        // Unexpected modal exits still revoke the request. The lease cleaner handles a crash.
        self.closeLocked() catch {};
    }

    /// A local submission or cancellation and a dashboard submission have one winner.
    /// A non-null return is the already-committed dashboard answer, owned by a.
    pub fn resolve(self: *Owner, a: Allocator, local_finished: bool) !?[]u8 {
        const lease = self.lease;
        if (!local_finished and !try hasAnswer(lease.active, lease.key)) return null;
        const guard = try presence.questionGate(lease.locks, lease.key);
        defer guard.close(iog.get());
        const response = lease.active.readFileAlloc(iog.get(), lease.key ++ ".answer", a, .limited(limit)) catch |err| switch (err) {
            error.FileNotFound => {
                if (local_finished) try self.closeLocked();
                return null;
            },
            else => return err,
        };
        errdefer a.free(response);
        try validate(a, self.args, response);
        try self.closeLocked();
        return response;
    }
};

pub const Peer = struct {
    alloc: Allocator,
    locks: Dir,
    active: Dir,
    key: presence.Key,
    id: presence.QuestionId,
    pid: u32,
    request: std.json.Parsed(Ask),

    pub fn open(a: Allocator, root: []const u8, record: presence.Record) !Peer {
        const id = record.question_id orelse return error.QuestionClosed;
        const io = iog.get();
        var registry = try iog.cwd().openDir(io, root, .{});
        defer registry.close(io);
        var active = try registry.openDir(io, "active", .{});
        errdefer active.close(io);
        var locks = try registry.openDir(io, "locks", .{});
        errdefer locks.close(io);
        const key = presence.keyFor(record.session_dir, record.sid);
        const guard = try presence.questionGate(locks, key);
        defer guard.close(io);
        if (!try presence.currentQuestion(a, active, locks, key, id, record.pid) or try hasAnswer(active, key)) return error.QuestionClosed;
        const bytes = try active.readFileAlloc(io, key ++ ".ask", a, .limited(limit));
        defer a.free(bytes);
        const request = try std.json.parseFromSlice(Ask, a, bytes, .{ .allocate = .alloc_always });
        return .{ .alloc = a, .active = active, .locks = locks, .key = key, .id = id, .pid = record.pid, .request = request };
    }

    pub fn deinit(self: *Peer) void {
        self.request.deinit();
        self.active.close(iog.get());
        self.locks.close(iog.get());
    }

    fn checkLocked(self: *Peer) !void {
        if (!try presence.currentQuestion(self.alloc, self.active, self.locks, self.key, self.id, self.pid) or
            try hasAnswer(self.active, self.key)) return error.QuestionClosed;
    }

    pub fn check(self: *Peer) !void {
        const guard = try presence.questionGate(self.locks, self.key);
        defer guard.close(iog.get());
        try self.checkLocked();
    }

    pub fn submit(self: *Peer, bytes: []const u8) !void {
        try validate(self.alloc, self.request.value, bytes);
        const guard = try presence.questionGate(self.locks, self.key);
        defer guard.close(iog.get());
        try self.checkLocked();
        try write(self.active, self.key ++ ".answer", bytes);
    }
};

test "dashboard answer has one winner and cannot be replayed for the next question" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    var lease = try presence.Lease.acquire(a, root, root, "peer", .needs_you);
    defer lease.deinit();
    const args: Ask = .{ .questions = &.{.{ .id = "q", .question = "Pick", .options = &.{.{ .label = "Blue" }}, .allow_other = false }} };
    const valid = "{\"cancelled\":false,\"answers\":[{\"id\":\"q\",\"answer\":\"Blue\",\"index\":0}]}";
    var owner = try Owner.begin(&lease, args);
    defer owner.deinit();
    var left = try Peer.open(a, root, lease.record);
    defer left.deinit();
    var right = try Peer.open(a, root, lease.record);
    defer right.deinit();
    try std.testing.expectError(error.InvalidAnswer, left.submit("{\"cancelled\":false,\"answers\":[]}"));
    try left.submit(valid);
    try std.testing.expectError(error.QuestionClosed, right.submit(valid));
    const accepted = (try owner.resolve(a, true)).?;
    defer a.free(accepted);
    try std.testing.expectEqualStrings(valid, accepted);
    var next = try Owner.begin(&lease, args);
    defer next.deinit();
    try std.testing.expectError(error.QuestionClosed, left.submit(valid));
    var fresh = try Peer.open(a, root, lease.record);
    defer fresh.deinit();
    try std.testing.expect(try next.resolve(a, true) == null);
    try std.testing.expectError(error.QuestionClosed, fresh.check());
}
