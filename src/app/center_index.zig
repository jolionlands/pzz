//! A single background scan of the command-center session store.
const std = @import("std");
const sessions = @import("center_sessions.zig");
const Row = @import("../modes/tui/command_center.zig").Row;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Flag = std.atomic.Value(bool);

var active = Flag.init(false);

pub const Result = struct {
    rows: []Row,
    arena: Arena,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
    }
};

/// Completed scans belong to this TUI run. Workers never touch these snapshots.
pub const Cache = struct {
    scopes: [2]?Result = .{ null, null },

    pub fn deinit(self: *Cache) void {
        for (&self.scopes) |*slot| if (slot.*) |*value| value.deinit();
    }

    pub fn replace(self: *Cache, all: bool, result: Result) void {
        const slot = &self.scopes[@intFromBool(all)];
        if (slot.*) |*old| old.deinit();
        slot.* = result;
    }

    pub fn lookup(self: *const Cache, all: bool, dir: []const u8) []const Row {
        // A local snapshot also gives the expanded scope a useful first page.
        const slot = self.scopes[@intFromBool(all)] orelse
            (if (all) self.scopes[0] else null) orelse return &.{};
        if (slot.rows.len == 0 or !slot.rows[0].current or
            !@import("center_presence.zig").samePathText(slot.rows[0].session_dir, dir)) return &.{};
        return slot.rows;
    }
};

pub const Job = struct {
    owner: Allocator,
    arena: ?Arena,
    thread: ?std.Thread = null,
    stopped: Flag = .init(false),
    completed: Flag = .init(false),
    taken: bool = false,
    rows: anyerror![]Row = error.NotReady,

    /// Runs at most one scan at a time. The query is copied before start
    /// returns; cancellation of this copy is controlled by Job.cancel().
    pub fn start(owner: Allocator, query: sessions.Query, comptime formatAge: anytype) !*Job {
        if (active.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return error.IndexBusy;
        errdefer active.store(false, .release);

        const self = try owner.create(Job);
        errdefer owner.destroy(self);
        self.* = .{ .owner = owner, .arena = Arena.init(std.heap.smp_allocator) };
        errdefer self.arena.?.deinit();
        const a = self.arena.?.allocator();
        const owned: sessions.Query = .{
            .dir = if (query.dir) |dir| try a.dupe(u8, dir) else null,
            .root = if (query.root) |root| try a.dupe(u8, root) else null,
            .project = try a.dupe(u8, query.project),
            .sid = try a.dupe(u8, query.sid),
            .name = try a.dupe(u8, query.name),
            .model = try a.dupe(u8, query.model),
            .working = query.working,
            .all_projects = query.all_projects,
            .cancel = &self.stopped,
        };
        self.thread = try std.Thread.spawn(.{}, struct {
            fn run(job: *Job, q: sessions.Query) void {
                job.rows = sessions.collect(job.arena.?.allocator(), std.heap.smp_allocator, q, formatAge);
                active.store(false, .release);
                job.completed.store(true, .release);
            }
        }.run, .{ self, owned });
        return self;
    }

    pub fn ready(self: *const Job) bool {
        return self.completed.load(.acquire);
    }

    pub fn cancel(self: *Job) void {
        self.stopped.store(true, .release);
    }

    fn join(self: *Job) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    /// Only a completed scan can transfer its arena to the caller. Any error
    /// leaves cleanup with the job. Call deinit() in either case.
    pub fn take(self: *Job) !Result {
        if (!self.ready()) return error.NotReady;
        if (self.taken) return error.AlreadyTaken;
        self.join();
        self.taken = true;
        const rows = try self.rows;
        const arena = self.arena.?;
        self.arena = null;
        return .{ .rows = rows, .arena = arena };
    }

    pub fn deinit(self: *Job) void {
        self.cancel();
        self.join();
        if (self.arena) |*arena| arena.deinit();
        self.owner.destroy(self);
    }
};

test "command center index owns the query and transfers rows beyond the lifetime of the job" {
    const alloc = std.testing.allocator;
    var title = "Live title".*;
    var model = "my-model".*;
    var project = "project".*;
    var sid = "active".*;
    const q: sessions.Query = .{ .dir = null, .project = &project, .sid = &sid, .name = &title, .model = &model, .working = true, .all_projects = false };
    const job = try Job.start(alloc, q, struct {
        fn format(_: Allocator, _: i64, _: i64) ![]const u8 {
            return "now";
        }
    }.format);
    var result = blk: {
        defer job.deinit();
        @memset(&title, '?');
        @memset(&model, '?');
        @memset(&project, '?');
        @memset(&sid, '?');
        job.join();
        try std.testing.expect(job.ready());
        const owned = try job.take();
        try std.testing.expectError(error.AlreadyTaken, job.take());
        break :blk owned;
    };
    defer result.deinit();
    try std.testing.expectEqualStrings("Live title", result.rows[0].title);
    try std.testing.expectEqualStrings("my-model", result.rows[0].model);
    try std.testing.expectEqualStrings("project", result.rows[0].project);
    try std.testing.expectEqualStrings("active", result.rows[0].sid);
}

test "command center index cancels between files without starting a second scan" {
    const iog = @import("iog");
    const Gate = struct {
        var entered: Flag = .init(false);
        var release: std.Io.Event = .unset;
        var visits: std.atomic.Value(usize) = .init(0);

        fn format(_: Allocator, _: i64, _: i64) ![]const u8 {
            _ = visits.fetchAdd(1, .monotonic);
            entered.store(true, .release);
            release.waitUncancelable(iog.get());
            return "now";
        }
    };
    Gate.entered.store(false, .release);
    Gate.visits.store(0, .monotonic);
    Gate.release = .unset;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a.jsonl", "b.jsonl" }) |path|
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = path, .data = "{\"type\":\"session\",\"cwd\":\"project\"}\n" });
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const q: sessions.Query = .{ .dir = dir, .project = "project", .sid = "", .name = "", .model = "", .working = false, .all_projects = false };
    const job = try Job.start(alloc, q, Gate.format);
    defer job.deinit();
    defer Gate.release.set(iog.get());
    const deadline = iog.unixMilli() + 5000;
    while (!Gate.entered.load(.acquire) and !job.ready() and iog.unixMilli() < deadline) try iog.sleepNs(std.time.ns_per_ms);
    try std.testing.expect(Gate.entered.load(.acquire));
    try std.testing.expect(!job.ready());
    try std.testing.expectError(error.NotReady, job.take());
    try std.testing.expectError(error.IndexBusy, Job.start(alloc, q, Gate.format));
    job.cancel();
    Gate.release.set(iog.get());
    job.join();
    try std.testing.expectError(error.Canceled, job.take());
    try std.testing.expectEqual(@as(usize, 1), Gate.visits.load(.acquire));
}
