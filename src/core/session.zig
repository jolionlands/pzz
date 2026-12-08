//! Session layer: JSONL persistence, replay, compaction, export.
const std = @import("std");
const schema = @import("session/schema.zig");
pub const writer = @import("session/writer.zig");
pub const reader = @import("session/reader.zig");
pub const fs_store = @import("session/fs_store.zig");
pub const null_store = @import("session/null_store.zig");
pub const selector = @import("session/selector.zig");
pub const fork = @import("session/fork.zig");
pub const path = @import("session/path.zig");
pub const tree = @import("session/tree.zig");
pub const compact = @import("session/compact.zig");
pub const summary = @import("session/summary.zig");
pub const @"export" = @import("session/export.zig");
pub const retry_state = @import("session/retry_state.zig");
pub const regress = @import("session/regress.zig");
pub const golden = @import("session/golden.zig");
pub const session_file = @import("session/session_file.zig");
pub const pi_format = @import("session/pi_format.zig");
pub const pi_interop = @import("session/pi_interop.zig");
pub const document = @import("session/document.zig");
pub const history = @import("session/history.zig");
pub const listing = @import("session/listing.zig");
pub const index = @import("session/index.zig");
pub const display = @import("session/display.zig");

pub const File = session_file.File;
pub const cleanOrphanTmpFiles = session_file.cleanOrphanTmpFiles;
pub const ensureSessionFile = session_file.ensureSessionFile;
pub const sessionFileExists = session_file.sessionFileExists;

pub const Event = schema.Event;
pub const event_version = schema.version_current;
pub const encodeEventAlloc = schema.encodeAlloc;
pub const decodeEventSlice = schema.decodeSlice;
pub const Writer = writer.Writer;
pub const FlushPolicy = writer.FlushPolicy;
pub const ReplayReader = reader.ReplayReader;
pub const ReplayOpts = reader.Opts;
pub const FsStore = fs_store.Store;
pub const NullStore = null_store.Store;
pub const MemoryStore = @import("session/memory_store.zig").Store;
pub const CompactCheckpoint = compact.Checkpoint;
pub const compactSession = compact.run;
pub const loadCompactCheckpoint = compact.loadCheckpoint;
pub const GeneratedSummary = compact.GeneratedSummary;
pub const generateSummary = compact.generateSummary;
pub const freeGeneratedSummary = compact.freeGeneratedSummary;
pub const SummaryCompactOptions = compact.SummaryCompactOptions;
pub const SummaryCompactStats = compact.SummaryCompactStats;
pub const SummaryCompactRun = compact.SummaryCompactRun;
pub const compactWithSummary = compact.compactWithSummary;
pub const PiCompactOptions = compact.PiCompactOptions;
pub const PiCompactRun = compact.PiCompactRun;
pub const PiCompactStats = compact.PiCompactStats;
pub const compactPi = compact.compactPi;
pub const pi_compaction = @import("session/pi_compaction.zig");
pub const exportMarkdown = @"export".toMarkdown;
pub const RetryState = retry_state.State;
pub const saveRetryState = retry_state.save;
pub const loadRetryState = retry_state.load;

pub const Reader = struct {
    vt: *const Vt,

    pub const Vt = struct {
        next: *const fn (self: *Reader) anyerror!?Event,
        deinit: *const fn (self: *Reader) void,
    };

    pub fn next(self: *Reader) !?Event {
        return self.vt.next(self);
    }

    pub fn deinit(self: *Reader) void {
        self.vt.deinit(self);
    }

    pub fn Bind(
        comptime T: type,
        comptime next_fn: fn (*T) anyerror!?Event,
        comptime deinit_fn: fn (*T) void,
    ) type {
        return struct {
            pub const vt = Vt{
                .next = nextFn,
                .deinit = deinitFn,
            };
            fn nextFn(r: *Reader) anyerror!?Event {
                const self: *T = @fieldParentPtr("reader", r);
                return next_fn(self);
            }
            fn deinitFn(r: *Reader) void {
                const self: *T = @fieldParentPtr("reader", r);
                deinit_fn(self);
            }
        };
    }
};

pub const SessionStore = struct {
    vt: *const Vt,

    pub const Vt = struct {
        append: *const fn (self: *SessionStore, sid: []const u8, ev: Event) anyerror!void,
        replay: *const fn (self: *SessionStore, sid: []const u8) anyerror!*Reader,
        deinit: *const fn (self: *SessionStore) void,
        /// The replay for a view of the session (what a resume shows and
        /// restores), not the model's history: a store that can leave big
        /// tool output on disk says so here. Null: the ordinary replay.
        replay_view: ?*const fn (self: *SessionStore, sid: []const u8) anyerror!*Reader = null,
    };

    pub fn append(self: *SessionStore, sid: []const u8, ev: Event) !void {
        return self.vt.append(self, sid, ev);
    }

    pub fn replay(self: *SessionStore, sid: []const u8) !*Reader {
        return self.vt.replay(self, sid);
    }

    /// The events of the session for a view of it: the same events as
    /// `replay`, except that a tool result too big to show comes shortened
    /// (`core.session.display`). Never the model's history.
    pub fn replayView(self: *SessionStore, sid: []const u8) !*Reader {
        if (self.vt.replay_view) |view| return view(self, sid);
        return self.vt.replay(self, sid);
    }

    pub fn deinit(self: *SessionStore) void {
        self.vt.deinit(self);
    }

    pub fn Bind(
        comptime T: type,
        comptime append_fn: fn (*T, []const u8, Event) anyerror!void,
        comptime replay_fn: fn (*T, []const u8) anyerror!*Reader,
        comptime deinit_fn: fn (*T) void,
    ) type {
        return struct {
            pub const vt = Vt{
                .append = appendFn,
                .replay = replayFn,
                .deinit = deinitFn,
            };
            fn appendFn(ss: *SessionStore, sid: []const u8, ev: Event) anyerror!void {
                const self: *T = @fieldParentPtr("session_store", ss);
                return append_fn(self, sid, ev);
            }
            fn replayFn(ss: *SessionStore, sid: []const u8) anyerror!*Reader {
                const self: *T = @fieldParentPtr("session_store", ss);
                return replay_fn(self, sid);
            }
            fn deinitFn(ss: *SessionStore) void {
                const self: *T = @fieldParentPtr("session_store", ss);
                deinit_fn(self);
            }
        };
    }

    /// `Bind` for a store in front of another one: a struct with an
    /// `inner: *SessionStore` field. The view replay goes to the inner
    /// store, so a wrapper never turns a view back into the whole replay.
    pub fn BindThrough(
        comptime T: type,
        comptime append_fn: fn (*T, []const u8, Event) anyerror!void,
        comptime replay_fn: fn (*T, []const u8) anyerror!*Reader,
        comptime deinit_fn: fn (*T) void,
    ) type {
        const base = Bind(T, append_fn, replay_fn, deinit_fn);
        return struct {
            pub const vt = Vt{
                .append = base.vt.append,
                .replay = base.vt.replay,
                .deinit = base.vt.deinit,
                .replay_view = viewFn,
            };
            fn viewFn(ss: *SessionStore, sid: []const u8) anyerror!*Reader {
                const self: *T = @fieldParentPtr("session_store", ss);
                return self.inner.replayView(sid);
            }
        };
    }
};

pub const Store = SessionStore;

test "session store contract dispatches through vtable" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        first: bool,
        second_null: bool,
        append_ct: usize,
        replay_ct: usize,
        sid_len: usize,
        deinit_ct: usize,
    };
    const ReaderImpl = struct {
        reader: Reader = .{ .vt = &Reader.Bind(@This(), @This().next, @This().deinit).vt },
        left: u8 = 0,

        fn next(self: *@This()) !?Event {
            if (self.left == 0) return null;
            self.left -= 1;
            return .{};
        }

        fn deinit(_: *@This()) void {}
    };

    const StoreImpl = struct {
        session_store: SessionStore = .{ .vt = &SessionStore.Bind(@This(), @This().append, @This().replay, @This().deinit).vt },
        append_ct: usize = 0,
        replay_ct: usize = 0,
        deinit_ct: usize = 0,
        sid_len: usize = 0,
        rdr: ReaderImpl = .{},

        fn append(self: *@This(), sid: []const u8, _: Event) !void {
            self.append_ct += 1;
            self.sid_len = sid.len;
        }

        fn replay(self: *@This(), sid: []const u8) !*Reader {
            self.replay_ct += 1;
            self.sid_len = sid.len;
            self.rdr.left = 1;
            return &self.rdr.reader;
        }

        fn deinit(self: *@This()) void {
            self.deinit_ct += 1;
        }
    };

    var impl = StoreImpl{};
    var store = &impl.session_store;

    try store.append("abc", .{});
    const rdr = try store.replay("abc");
    defer rdr.deinit();

    const first = (try rdr.next()) != null;
    const second_null = (try rdr.next()) == null;
    store.deinit();
    try oh.snap(@src(),
        \\core.session.test.session store contract dispatches through vtable.Snap
        \\  .first: bool = true
        \\  .second_null: bool = true
        \\  .append_ct: usize = 1
        \\  .replay_ct: usize = 1
        \\  .sid_len: usize = 3
        \\  .deinit_ct: usize = 1
    ).expectEqual(Snap{
        .first = first,
        .second_null = second_null,
        .append_ct = impl.append_ct,
        .replay_ct = impl.replay_ct,
        .sid_len = impl.sid_len,
        .deinit_ct = impl.deinit_ct,
    });
}
