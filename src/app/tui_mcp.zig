const std = @import("std");
const core = @import("../core.zig");
const tui = @import("../modes/tui/harness.zig");
const Overlay = @import("../modes/tui/overlay.zig").Overlay;
const manage = @import("mcp_manage.zig");
const status = @import("mcp_status.zig");
const commands = @import("mcp_cmd.zig");

pub fn arguments(prompt: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, prompt, " \t\r\n");
    if (!std.mem.startsWith(u8, line, "/mcp")) return null;
    if (line.len > 4 and !std.ascii.isWhitespace(line[4])) return null;
    return std.mem.trim(u8, line[4..], " \t\r\n");
}

const DetailOrigin = enum { direct, servers, actions };

pub const Panel = struct {
    alloc: std.mem.Allocator,
    tools: *core.tools.builtin.Runtime,
    options: commands.Options,
    login: manage.LoginJob = .{},
    next_poll_ms: i64 = 0,
    connection_states: u64 = 0,
    details: ?DetailOrigin = null,
    server_selection: usize = 0,

    fn connectionStates(self: *const Panel) u64 {
        var hash = std.hash.Wyhash.init(0);
        if (self.tools.mcp) |manager| for (manager.servers) |*server| {
            hash.update(&.{@as(u8, @intCast(server.state.load(.acquire)))});
        };
        return hash.final();
    }

    fn replace(self: *Panel, ui: *tui.Ui, next: ?Overlay) void {
        if (ui.ov) |*old| old.deinit(self.alloc);
        ui.ov = next;
        self.details = null;
    }

    fn servers(self: *Panel, ui: *tui.Ui) !void {
        self.connection_states = self.connectionStates();
        const labels = try manage.rows(self.alloc, self.tools.mcp, self.tools.mcp_disabled, self.options.agent_dir != null);
        var menu = Overlay.initDyn(labels, "MCP servers", .mcp);
        menu.hint = if (self.tools.mcp == null and self.tools.mcp_disabled.len == 0)
            "No servers in this session.  Esc: close"
        else
            "Enter: open  Esc: close";
        menu.sel = @min(self.server_selection, labels.len -| 1);
        menu.fixScroll();
        self.replace(ui, menu);
    }

    fn serverTitle(self: *Panel, prefix: []const u8, server: []const u8) ![]u8 {
        const name = try @import("../modes/tui/files_widget.zig").sanitizeTerminalLabel(self.alloc, server);
        defer self.alloc.free(name);
        return std.fmt.allocPrint(self.alloc, "{s} {s}", .{ prefix, name });
    }

    fn actions(self: *Panel, ui: *tui.Ui, server: []const u8) !void {
        const title = try self.serverTitle("Manage", server);
        errdefer self.alloc.free(title);
        const labels = try manage.actionRows(self.alloc, self.tools.mcp, server, self.options.agent_dir != null);
        var menu = Overlay.initDyn(labels, title, .mcp);
        menu.mcp_title = title;
        menu.mcp_server = server;
        menu.hint = "Enter: select  Left: servers  Esc/q: close";
        self.replace(ui, menu);
    }

    fn removalScope(self: *Panel, ui: *tui.Ui, server: []const u8) !?bool {
        return manage.removeLocal(self.alloc, self.options, server) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                self.replace(ui, null);
                try ui.tr.infoText("Could not identify a single editable server definition. Check /mcp help and choose the configuration scope explicitly.");
                return null;
            },
        };
    }

    fn confirmRemoval(self: *Panel, ui: *tui.Ui, server: []const u8) !void {
        const local = try self.removalScope(ui, server) orelse return;
        var menu = Overlay.init(&.{ "Cancel", "Remove server" }, 0);
        menu.mcp_title = try self.serverTitle(if (local) "Remove project configuration for" else "Remove profile configuration for", server);
        menu.title = menu.mcp_title.?;
        menu.kind = .mcp;
        menu.mcp_server = server;
        menu.hint = "Enter: select  Left: back  Esc/q: close";
        menu.mcp_confirm_remove = true;
        menu.mcp_remove_local = local;
        self.replace(ui, menu);
    }

    fn show(ui: *tui.Ui, message: []const u8) !void {
        const text = std.mem.trimEnd(u8, message, "\r\n");
        if (text.len != 0) try ui.tr.infoText(text);
    }

    /// Result rows stay in the modal so Esc restores the editor even during a turn.
    fn document(self: *Panel, ui: *tui.Ui, title: []const u8, message: []const u8, parent: DetailOrigin, server: ?[]const u8) !void {
        var rows: std.ArrayList([]u8) = .empty;
        errdefer {
            for (rows.items) |row| self.alloc.free(row);
            rows.deinit(self.alloc);
        }
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, message, "\r\n"), '\n');
        while (lines.next()) |line| {
            try rows.ensureUnusedCapacity(self.alloc, 1);
            rows.appendAssumeCapacity(try self.alloc.dupe(u8, std.mem.trimEnd(u8, line, "\r")));
        }
        var menu = Overlay.initDyn(try rows.toOwnedSlice(self.alloc), title, .mcp);
        menu.mcp_server = server;
        menu.hint = "Left: back  Up/Down: browse  Esc: close";
        self.replace(ui, menu);
        self.details = parent;
    }

    pub fn poll(self: *Panel, ui: *tui.Ui) !bool {
        var result: std.Io.Writer.Allocating = .init(self.alloc);
        defer result.deinit();
        var changed = try self.login.poll(&result.writer);
        if (changed) try show(ui, result.written());
        if (ui.ov) |menu| if (menu.kind == .mcp and menu.mcp_server == null and self.details == null) {
            const now = @import("iog").unixMilli();
            if (now >= self.next_poll_ms) {
                self.next_poll_ms = now + 250;
                if (self.connection_states != self.connectionStates()) {
                    self.server_selection = menu.sel;
                    try self.servers(ui);
                    changed = true;
                }
            }
        };
        return changed;
    }

    pub fn submit(self: *Panel, ui: *tui.Ui, arg: []const u8, busy: bool) !void {
        if (arg.len == 0) {
            self.server_selection = 0;
            return self.servers(ui);
        }
        var result: std.Io.Writer.Allocating = .init(self.alloc);
        defer result.deinit();
        switch (try manage.run(self.alloc, &result.writer, self.tools.mcp, self.tools.mcp_disabled, self.options, &self.login, arg, busy)) {
            .notice => try show(ui, result.written()),
            .servers => try self.document(ui, "MCP status", result.written(), .direct, null),
            .tools => try self.document(ui, "MCP tools", result.written(), .direct, null),
            .help => try self.document(ui, "MCP help", result.written(), .direct, null),
        }
    }

    fn pick(self: *Panel, ui: *tui.Ui, busy: bool) !void {
        const menu = ui.ov.?;
        const profile = self.options.agent_dir != null;
        const server = menu.mcp_server orelse {
            const picked = manage.selection(self.tools.mcp, self.tools.mcp_disabled, profile, menu.sel) orelse return;
            self.server_selection = menu.sel;
            switch (picked) {
                .server => |name| try self.actions(ui, name),
                .add => {
                    self.replace(ui, null);
                    try ui.ed.setText("/mcp add ");
                    try ui.tr.infoText("Add a server with /mcp add NAME --url URL or /mcp add NAME -- COMMAND.");
                },
                .help => {
                    try self.submit(ui, "help", busy);
                    self.details = .servers;
                },
            }
            return;
        };
        var result: std.Io.Writer.Allocating = .init(self.alloc);
        defer result.deinit();
        if (menu.mcp_confirm_remove) {
            if (menu.sel == 0) return self.actions(ui, server);
            const local = try self.removalScope(ui, server) orelse return;
            if (local != menu.mcp_remove_local) return self.confirmRemoval(ui, server);
            const args: []const []const u8 = if (local)
                &.{ "remove", server, "-l" }
            else
                &.{ "remove", server };
            try manage.runArgv(self.alloc, &result.writer, self.tools.mcp, self.options, &self.login, args, busy);
        } else {
            const action = manage.action(self.tools.mcp, server, profile, menu.sel) orelse return;
            switch (action) {
                .tools => {
                    try status.write(self.alloc, &result.writer, self.tools.mcp, self.tools.mcp_disabled, server);
                    return self.document(ui, "MCP tools", result.written(), .actions, server);
                },
                .remove => return self.confirmRemoval(ui, server),
                .retry, .login => try manage.runArgv(self.alloc, &result.writer, self.tools.mcp, self.options, &self.login, &.{ @tagName(action), server }, busy),
                .help => {
                    _ = try manage.run(self.alloc, &result.writer, self.tools.mcp, self.tools.mcp_disabled, self.options, &self.login, "help", busy);
                    return self.document(ui, "MCP help", result.written(), .actions, server);
                },
            }
        }
        self.replace(ui, null);
        try show(ui, result.written());
    }

    pub fn key(self: *Panel, ui: *tui.Ui, input: tui.editor.Key, busy: bool) !void {
        switch (input) {
            .up => ui.ov.?.up(),
            .down => ui.ov.?.down(),
            .enter => if (self.details == null) try self.pick(ui, busy),
            .left => if (self.details) |parent| switch (parent) {
                .direct => self.replace(ui, null),
                .servers => try self.servers(ui),
                .actions => try self.actions(ui, ui.ov.?.mcp_server.?),
            } else if (ui.ov.?.mcp_confirm_remove) {
                try self.actions(ui, ui.ov.?.mcp_server.?);
            } else if (ui.ov.?.mcp_server != null) {
                try self.servers(ui);
            },
            .esc, .ctrl_c => self.replace(ui, null),
            .char => |ch| if (ch == 'q') self.replace(ui, null),
            else => {},
        }
    }
};

test "MCP management keyboard opens a server, cancels removal and returns to the composer" {
    const a = std.testing.allocator;
    var ui = try tui.Ui.init(a, 80, 24, "local", "test");
    defer ui.deinit();
    var runtime = core.tools.builtin.Runtime.init(.{ .alloc = a, .mcp_disabled = &.{"example"} });
    defer runtime.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const iog = @import("iog");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"mcpServers":{"example":{"url":"http://127.0.0.1/mcp","enabled":false}}}
    });
    const profile = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(profile);
    var panel: Panel = .{ .alloc = a, .tools = &runtime, .options = .{ .agent_dir = profile, .cwd = profile } };
    defer panel.login.deinit();
    try panel.submit(&ui, "", false);
    try panel.key(&ui, .enter, false);
    try std.testing.expectEqualStrings("Manage example", ui.ov.?.title);
    try panel.key(&ui, .down, false);
    try panel.key(&ui, .enter, false);
    try std.testing.expect(ui.ov.?.mcp_confirm_remove);
    try std.testing.expectEqualStrings("Cancel", ui.ov.?.selected().?);
    try panel.key(&ui, .enter, false);
    try panel.key(&ui, .left, false);
    try std.testing.expectEqualStrings("MCP servers", ui.ov.?.title);
    try panel.key(&ui, .down, false);
    try panel.key(&ui, .enter, false);
    try std.testing.expect(ui.ov == null);
    try std.testing.expectEqualStrings("/mcp add ", ui.ed.text());
    try std.testing.expect(arguments("/mcp-other") == null);
    try panel.submit(&ui, "", false);
    try panel.key(&ui, .enter, false);
    try panel.key(&ui, .down, false);
    try panel.key(&ui, .enter, false);
    try panel.key(&ui, .down, false);
    try panel.key(&ui, .esc, false);
    try std.testing.expect(ui.ov == null);
    try std.testing.expectEqualStrings("/mcp add ", ui.ed.text());
}

test "MCP tools and help are dismissible and leave the active draft untouched" {
    const a = std.testing.allocator;
    var ui = try tui.Ui.init(a, 80, 24, "local", "test");
    defer ui.deinit();
    var runtime = core.tools.builtin.Runtime.init(.{ .alloc = a, .mcp_disabled = &.{ "first", "second" } });
    defer runtime.deinit();
    var panel: Panel = .{ .alloc = a, .tools = &runtime, .options = .{} };
    defer panel.login.deinit();
    try ui.ed.setText("existing draft");
    const baseline = ui.tr.blocks.items.len;
    try panel.submit(&ui, "", true);
    try panel.key(&ui, .down, true);
    try panel.key(&ui, .enter, true);
    try panel.key(&ui, .enter, true);
    try std.testing.expectEqualStrings("MCP tools", ui.ov.?.title);
    try std.testing.expectEqualStrings("second  disabled", ui.ov.?.selected().?);
    try panel.key(&ui, .left, true);
    try std.testing.expectEqualStrings("Manage second", ui.ov.?.title);
    try panel.key(&ui, .left, true);
    try std.testing.expectEqual(@as(usize, 1), ui.ov.?.sel);
    try panel.key(&ui, .esc, true);
    for ([_][]const u8{ "second", "tools second", "status", "help" }) |query| {
        try panel.submit(&ui, query, true);
        try std.testing.expect(ui.ov != null);
        try panel.key(&ui, .enter, true);
        try panel.key(&ui, .esc, true);
        try std.testing.expect(ui.ov == null);
    }
    try std.testing.expectEqualStrings("existing draft", ui.ed.text());
    try std.testing.expectEqual(baseline, ui.tr.blocks.items.len);
}
