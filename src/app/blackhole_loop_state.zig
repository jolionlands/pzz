//! P17 durable loop state in `Options.state_dir`: the 30s retry gate,
//! per-model cooldowns and cumulative usage. Pending ledger batches live in
//! the pinned `<agent_dir>/pi-blackhole/<sid>-pending.json` (blackhole.zig).
//! A missing file is the empty state; a corrupt one is an error (never reset).
const std = @import("std");
const iog = @import("iog");
const model = @import("blackhole_loop_model.zig");

const Allocator = std.mem.Allocator;

pub const state_file = "p17-state.json";

pub const Cooldown = struct { key: []const u8, until: u64 };

pub const State = struct {
    gateUntil: u64 = 0,
    cooldowns: []const Cooldown = &.{},
    usage: model.Usage = .{},
};

fn readAll(a: Allocator, dir: std.Io.Dir, name: []const u8) !?[]u8 {
    const file = iog.openFile(dir, name, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer iog.close(file);
    return try iog.readFileAllocHandle(a, file, 4 * 1024 * 1024);
}

fn writeJson(a: Allocator, dir: std.Io.Dir, name: []const u8, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    try @import("../core/fs_secure.zig").atomicWriteAt(dir, name, out.written());
}

pub fn loadState(a: Allocator, dir: std.Io.Dir) !State {
    const raw = (try readAll(a, dir, state_file)) orelse return .{};
    return std.json.parseFromSliceLeaky(State, a, raw, .{ .ignore_unknown_fields = true });
}

pub fn saveState(a: Allocator, dir: std.Io.Dir, s: State) !void {
    try writeJson(a, dir, state_file, s);
}

pub fn cooldownUntil(s: State, key: []const u8) u64 {
    for (s.cooldowns) |c| if (std.mem.eql(u8, c.key, key)) return c.until;
    return 0;
}

/// Sets (or replaces) the cooldown for `key`.
pub fn setCooldown(a: Allocator, s: *State, key: []const u8, until: u64) Allocator.Error!void {
    var list: std.ArrayList(Cooldown) = .empty;
    for (s.cooldowns) |c| if (!std.mem.eql(u8, c.key, key)) try list.append(a, c);
    try list.append(a, .{ .key = key, .until = until });
    s.cooldowns = try list.toOwnedSlice(a);
}
