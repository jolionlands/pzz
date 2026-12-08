//! The overlays of the owner's `pi-blackhole` 0.5.3 package (row P17, part D):
//! the changelog viewer and the settings flow, drawn as the package's centred
//! `ctx.ui.custom(..., { overlay: true, overlayOptions: { anchor: "center",
//! width: "92%", maxHeight: "95%" } })` boxes (`src/changelog/changelog.ts:496-501`,
//! `src/pi-base/settings/config-flow.ts:614-616`).
//!
//! One widget owns the screen that is open. The runtime hands it the keys and
//! asks it to paint; a key that closes it returns `.close`.
const std = @import("std");
const frame_mod = @import("frame.zig");
const box = @import("blackhole_box.zig");
const changelog = @import("blackhole_changelog.zig");
const settings_ui = @import("blackhole_settings_ui.zig");
const st = @import("../../app/blackhole_settings.zig");
const iog = @import("iog");
const editor = @import("editor.zig");

const Allocator = std.mem.Allocator;
const Frame = frame_mod.Frame;
const Key = editor.Key;

pub const Outcome = enum { keep, close };

pub const Screen = union(enum) {
    changelog: changelog.Viewer,
    settings: *settings_ui.Flow,
};

pub const Widget = struct {
    alloc: Allocator,
    /// Everything the open screen keeps between renders.
    state: std.heap.ArenaAllocator,
    /// What one render builds.
    scratch: std.heap.ArenaAllocator,
    screen: Screen,

    /// `/blackhole changelog`: the changelog viewer.
    pub fn openChangelog(alloc: Allocator) Allocator.Error!*Widget {
        const self = try alloc.create(Widget);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .state = std.heap.ArenaAllocator.init(alloc),
            .scratch = std.heap.ArenaAllocator.init(alloc),
            .screen = undefined,
        };
        errdefer self.state.deinit();
        errdefer self.scratch.deinit();
        self.screen = .{ .changelog = try changelog.Viewer.init(self.state.allocator()) };
        return self;
    }

    /// `/blackhole settings`: the package's config flow, over the agent
    /// directory's global file and the project's `.pi/` file.
    pub fn openSettings(alloc: Allocator, agent_dir: []const u8, cwd: ?[]const u8, session: ?st.Session) !*Widget {
        const self = try alloc.create(Widget);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .state = std.heap.ArenaAllocator.init(alloc),
            .scratch = std.heap.ArenaAllocator.init(alloc),
            .screen = undefined,
        };
        errdefer self.state.deinit();
        errdefer self.scratch.deinit();
        const a = self.state.allocator();
        const env_map = try a.create(std.process.Environ.Map);
        env_map.* = try iog.environMap(a);
        const paths: st.Paths = .{
            .session = session,
            .global_dir = try std.fs.path.join(a, &.{ agent_dir, st.config_dir }),
            .project_dir = if (cwd) |dir| try std.fs.path.join(a, &.{ dir, ".pi" }) else null,
        };
        const flow = try a.create(settings_ui.Flow);
        flow.* = try settings_ui.Flow.init(a, paths, .{ .map = env_map });
        self.screen = .{ .settings = flow };
        return self;
    }

    /// What the flow wants shown after it closes (a project file written).
    pub fn takeNotice(self: *Widget) ?[]const u8 {
        return switch (self.screen) {
            .settings => |flow| flow.takeNotice(),
            else => null,
        };
    }

    pub fn deinit(self: *Widget) void {
        self.state.deinit();
        self.scratch.deinit();
        self.alloc.destroy(self);
    }

    pub fn handleKey(self: *Widget, key: Key) !Outcome {
        _ = self.scratch.reset(.retain_capacity);
        const scratch = self.scratch.allocator();
        switch (self.screen) {
            .changelog => |*viewer| {
                const outcome = try viewer.handleKey(scratch, key);
                return if (outcome == .close) .close else .keep;
            },
            .settings => |flow| {
                const outcome = try flow.handleKey(scratch, key);
                switch (outcome) {
                    .keep => return .keep,
                    .close => return .close,
                    // The selector's "Display Changelog" entry opens the viewer
                    // in place of the flow (`blackhole-settings.ts:534-536`).
                    .changelog => {
                        const viewer = try changelog.Viewer.init(self.state.allocator());
                        self.screen = .{ .changelog = viewer };
                        return .keep;
                    },
                }
            },
        }
    }

    pub fn render(self: *Widget, frm: *Frame) !void {
        try self.renderArea(frm, 0, 0, frm.w, frm.h);
    }

    /// Paint the box centred inside `[ax, ay]` × `aw × ah`: the whole frame in
    /// the fullscreen TUI, the editor slot in a regular-mode document.
    pub fn renderArea(self: *Widget, frm: *Frame, ax: usize, ay: usize, aw: usize, ah: usize) !void {
        if (aw < 8 or ah < 8) return;
        _ = self.scratch.reset(.retain_capacity);
        const scratch = self.scratch.allocator();
        const width = box.overlayWidth(aw);
        const rows: []const box.Row = switch (self.screen) {
            .changelog => |*viewer| blk: {
                viewer.terminal_rows = ah;
                break :blk try viewer.render(scratch, width);
            },
            .settings => |flow| blk: {
                flow.terminal_rows = ah;
                break :blk try flow.render(scratch, width);
            },
        };
        const max_height = box.overlayMaxHeight(ah);
        const shown = rows[0..@min(rows.len, max_height)];
        const x0 = ax + (aw -| width) / 2;
        const y0 = ay + (ah -| shown.len) / 2;
        try box.paint(frm, x0, y0, shown);
    }
};


test "P17 overlay propagates an allocation failure during changelog scrolling" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const widget = try Widget.openChangelog(failing.allocator());
    defer widget.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, widget.handleKey(.page_down));
}
