//! CM-9: Pi's session half of one `codemode` run.
//!
//! Pi source: `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js`
//! (`readCodemodeStore` :227-246, the `codemode-store` append :546-550) and
//! `.../runtime/execution.js` (`serializeStore` :45-52). Plan:
//! `docs/ux/2026-11-03-codemode-plan.md` §CM-7 ("per-call wiring CM-9 owns") and §CM-9.
//!
//! A `codemode` script's `store(key, value)`/`load(key)` state is **session state**: Pi replays the
//! branch's `codemode-store` custom entries before the script starts, and a successful script
//! appends one more entry with its `{ set, delete }` writes. `src/core/tools/codemode_run.zig` owns
//! the replay and the encoding; this module supplies the two hooks the executor asks for, over the
//! session store the loop already writes.
//!
//! The entries a run reads are allocated from the session's own arena and stay valid for that run
//! (dispatch is synchronous, decision D-5a). A later call resets the arena, exactly as Pi re-reads
//! the branch per call.

const std = @import("std");
const iog = @import("iog");
const tools = @import("../tools.zig");
const builtin = @import("builtin.zig");
const codemode_run = @import("codemode_run.zig");
const codemode_store = @import("../codemode/store.zig");
const session = @import("../session.zig");

pub const Session = struct {
    /// The vtable the tool runtime calls before a script runs. The field name is the one
    /// `builtin.CodemodeHook.Bind` finds (`@fieldParentPtr("codemode_hook", …)`).
    codemode_hook: builtin.CodemodeHook,
    /// Pi's `options.appendEntry`: the custom entry a successful run's writes become.
    append_entry: codemode_run.AppendEntry,
    alloc: std.mem.Allocator,
    store: *session.SessionStore,
    sid: []const u8,
    /// Where Pi's `onUpdate` goes, when the app has a row to refresh (the TUI). Null keeps the
    /// executor's snapshots to itself: the finished result still carries `details.calls`.
    update: ?*codemode_run.Update = null,
    /// The branch entries of the current run, reset per `fill`.
    arena: std.heap.ArenaAllocator,

    /// A session hook over the loop's own store. `sid` is borrowed and must outlive the run.
    pub fn init(alloc: std.mem.Allocator, store: *session.SessionStore, sid: []const u8) Session {
        return .{
            .codemode_hook = .{ .vt = &builtin.CodemodeHook.Bind(Session, fill).vt },
            .append_entry = .{ .vt = &codemode_run.AppendEntry.Bind(Session, append).vt },
            .alloc = alloc,
            .store = store,
            .sid = sid,
            .arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// `fill` (`builtin.CodemodeHook.Vt.fill`): the branch's `codemode-store` entries, Pi's
    /// `appendEntry`, and `onUpdate` when the app has a row to refresh.
    fn fill(self: *Session, call: tools.Call, opts: *codemode_run.Options) anyerror!void {
        _ = call;
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        var entries: std.ArrayList(codemode_store.Entry) = .empty;
        if (self.store.replay(self.sid)) |reader| {
            defer reader.deinit();
            while (reader.next() catch |err| switch (err) {
                // A session that cannot be read has no store yet: Pi's `readCodemodeStore` sees an
                // empty branch.
                error.FileNotFound => null,
                else => return err,
            }) |event| {
                const custom = event.custom orelse continue;
                for (custom) |record| {
                    try entries.append(a, .{
                        .custom_type = try a.dupe(u8, record.custom_type),
                        .data_json = try a.dupe(u8, record.data_json),
                    });
                }
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        opts.store_entries = entries.items;
        opts.append_entry = &self.append_entry;
        if (self.update) |update| opts.on_update = update;
    }

    /// `options.appendEntry(CODEMODE_STORE_ENTRY_TYPE, { set, delete })` (`execute.js:546-550`):
    /// one custom session entry. The loop's store copies the event the way it copies every other
    /// one (`fs_store` encodes it, the null store drops it).
    fn append(self: *Session, entry_type: []const u8, data_json: []const u8) anyerror!void {
        var records = [_]session.Event.Custom{.{
            .custom_type = entry_type,
            .data_json = data_json,
        }};
        try self.store.append(self.sid, .{
            .at_ms = iog.unixMilli(),
            .custom = &records,
            .data = .{ .noop = {} },
        });
    }
};
