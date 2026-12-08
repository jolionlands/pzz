//! Shared vscreen wrapper for the interactive (PTY) harnesses.
//!
//! Lives apart from the platform harness so the Windows pipe harness and the
//! POSIX forkpty harness parse the child's ANSI stream identically.
const std = @import("std");
const vscreen = @import("../modes/tui/vscreen.zig");

/// VScreen wrapper that accumulates raw bytes alongside parsed screen state.
/// Uses two strategies to build searchable plain text:
/// 1. ANSI-stripped raw bytes — captures ALL printable text including transient
///    content that a diff-based renderer may overwrite within a single chunk.
/// 2. VScreen grid snapshots on DEC sync frame boundaries — captures complete
///    screen content after each frame, including characters the diff renderer
///    omits (unchanged cells).
pub const PtyScreen = struct {
    vs: vscreen.VScreen,
    raw: std.ArrayList(u8),
    plain: std.ArrayList(u8),
    esc_state: EscState,
    prev_hash: u64,

    /// DEC synchronized update reset — marks end of a complete frame.
    const sync_rst = "\x1b[?2026l";

    const EscState = enum { ground, escape, esc_inter, csi_param, osc_string, dcs_string, sos_string, apc_string, st_esc };

    pub fn init(alloc: std.mem.Allocator, w: usize, h: usize) !PtyScreen {
        return .{
            .vs = try vscreen.VScreen.init(alloc, w, h),
            .raw = .empty,
            .plain = .empty,
            .esc_state = .ground,
            .prev_hash = 0,
        };
    }

    pub fn resize(self: *PtyScreen, w: usize, h: usize) !void {
        try self.vs.resize(w, h);
        self.prev_hash = 0;
    }

    pub fn deinit(self: *PtyScreen) void {
        const alloc = self.vs.alloc;
        self.plain.deinit(alloc);
        self.raw.deinit(alloc);
        self.vs.deinit();
        self.* = undefined;
    }

    pub fn feed(self: *PtyScreen, data: []const u8) !void {
        try self.raw.appendSlice(self.vs.alloc, data);
        // Strategy 1: ANSI-stripped raw bytes for transient content.
        try self.stripAnsi(data);
        // Strategy 2: Feed VScreen in frame-aligned chunks, snapshotting
        // after each DEC sync reset (end-of-frame marker). This captures
        // every complete frame — including ones immediately overwritten
        // by the next frame in the same read.
        var pos: usize = 0;
        while (pos < data.len) {
            if (std.mem.indexOfPos(u8, data, pos, sync_rst)) |end| {
                const frame_end = end + sync_rst.len;
                self.vs.feed(data[pos..frame_end]);
                try self.snapshotIfChanged();
                pos = frame_end;
            } else {
                self.vs.feed(data[pos..]);
                try self.snapshotIfChanged();
                break;
            }
        }
    }

    pub fn snapshotIfChanged(self: *PtyScreen) !void {
        self.snapshotImpl(true) catch {};
    }

    pub fn snapshotForce(self: *PtyScreen) !void {
        try self.snapshotImpl(false);
    }

    fn snapshotImpl(self: *PtyScreen, dedup: bool) !void {
        const cell_bytes = std.mem.sliceAsBytes(self.vs.cells);
        const hash = std.hash.Wyhash.hash(0, cell_bytes);
        if (dedup and hash == self.prev_hash) return;
        self.prev_hash = hash;
        const alloc = self.vs.alloc;
        var r: usize = 0;
        while (r < self.vs.h) : (r += 1) {
            const row = try self.vs.rowText(alloc, r);
            defer alloc.free(row);
            if (row.len > 0) {
                try self.plain.appendSlice(alloc, row);
                try self.plain.append(alloc, '\n');
            }
        }
    }

    fn stripAnsi(self: *PtyScreen, data: []const u8) !void {
        var st = self.esc_state;
        for (data) |byte| {
            st = switch (st) {
                .ground => switch (byte) {
                    0x1b => .escape,
                    0x00...0x1a, 0x1c...0x1f => .ground,
                    0x80...0x9f => .ground,
                    else => blk: {
                        try self.plain.append(self.vs.alloc, byte);
                        break :blk .ground;
                    },
                },
                .escape => switch (byte) {
                    '[' => .csi_param,
                    ']' => .osc_string,
                    'P' => .dcs_string,
                    '^' => .sos_string,
                    '_' => .apc_string,
                    'N', 'O' => .ground,
                    0x20...0x2f => .esc_inter,
                    else => .ground,
                },
                .esc_inter => if (byte >= 0x30 and byte <= 0x7e) .ground else .esc_inter,
                .csi_param => if (byte >= 0x40 and byte <= 0x7e) .ground else .csi_param,
                .osc_string => switch (byte) {
                    0x07 => .ground,
                    0x1b => .st_esc,
                    else => .osc_string,
                },
                .dcs_string, .sos_string, .apc_string => switch (byte) {
                    0x1b => .st_esc,
                    else => st,
                },
                .st_esc => .ground,
            };
        }
        self.esc_state = st;
    }

    pub fn hasText(self: *const PtyScreen, needle: []const u8) !bool {
        return screenHasText(&self.vs, self.vs.alloc, needle);
    }

    /// The whole document this stream left in the terminal: the rows that
    /// scrolled off the top, then the rows still on screen (IR-1). The
    /// visible grid alone cannot tell a scrolled-off line from one that was
    /// never drawn.
    pub fn docText(self: *const PtyScreen) ![]u8 {
        return self.vs.docText(self.vs.alloc);
    }

    pub fn textGrid(self: *const PtyScreen) ![]u8 {
        const alloc = self.vs.alloc;
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(alloc);
        var r: usize = 0;
        while (r < self.vs.h) : (r += 1) {
            const row = try self.vs.rowText(alloc, r);
            defer alloc.free(row);
            try buf.appendSlice(alloc, row);
            try buf.append(alloc, '\n');
        }
        return try buf.toOwnedSlice(alloc);
    }
};

pub fn screenHasText(vs: *const vscreen.VScreen, alloc: std.mem.Allocator, needle: []const u8) !bool {
    var r: usize = 0;
    while (r < vs.h) : (r += 1) {
        const row = try vs.rowText(alloc, r);
        defer alloc.free(row);
        if (std.mem.indexOf(u8, row, needle) != null) return true;
    }
    return false;
}
