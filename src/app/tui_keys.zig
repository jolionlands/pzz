const std = @import("std");
const iog = @import("iog");
const tui = @import("../modes/tui/harness.zig");
const Overlay = @import("../modes/tui/overlay.zig").Overlay;
const settings = @import("pi_settings.zig");

pub const Action = enum {
    command_center,
    stop_turn,
    voice,

    fn title(self: Action) []const u8 {
        return switch (self) {
            .command_center => "Open command center",
            .stop_turn => "Stop running turn",
            .voice => "Dictation shortcut",
        };
    }
};

pub const Shortcut = enum {
    left,
    escape,
    f5,
    f6,
    f7,
    f8,
    alt_m,
    alt_i,
    alt_s,
    off,

    fn fromKey(key: tui.editor.Key) ?Shortcut {
        return switch (key) {
            .left => .left,
            .esc => .escape,
            .f5 => .f5,
            .f6 => .f6,
            .f7 => .f7,
            .f8 => .f8,
            .alt_m => .alt_m,
            .alt_i => .alt_i,
            .alt_s => .alt_s,
            else => null,
        };
    }

    fn label(self: Shortcut) []const u8 {
        return switch (self) {
            .left => "Left",
            .escape => "Esc",
            .f5 => "F5",
            .f6 => "F6",
            .f7 => "F7",
            .f8 => "F8",
            .alt_m => "Alt+M",
            .alt_i => "Alt+I",
            .alt_s => "Alt+S",
            .off => "Off",
        };
    }

    fn allowed(self: Shortcut, action: Action) bool {
        return switch (self) {
            .left => action == .command_center,
            .escape => action == .stop_turn,
            .f5, .f6, .f7, .f8 => true,
            .alt_m, .alt_i, .alt_s, .off => action == .voice,
        };
    }
};

pub fn pathAlloc(a: std.mem.Allocator, profile: ?[]const u8, home: ?[]const u8) !?[]u8 {
    if (profile) |dir| return try std.fs.path.join(a, &.{ dir, "pz-keybindings.json" });
    if (home) |dir| return try std.fs.path.join(a, &.{ dir, ".pz", "keybindings.json" });
    return null;
}

pub const Bindings = struct {
    command_center: Shortcut = .left,
    stop_turn: Shortcut = .escape,
    voice: Shortcut = .alt_m,

    fn get(self: Bindings, action: Action) Shortcut {
        return switch (action) {
            .command_center => self.command_center,
            .stop_turn => self.stop_turn,
            .voice => self.voice,
        };
    }

    fn owner(self: Bindings, shortcut: Shortcut, except: ?Action) ?Action {
        for (action_list) |action| {
            if (except != action and self.get(action) == shortcut) return action;
        }
        return null;
    }

    // Three actions can occupy at most three of the four function keys.
    fn fleet(self: Bindings) Shortcut {
        for ([_]Shortcut{ .f6, .f7, .f8 }) |candidate| {
            if (self.owner(candidate, null) == null) return candidate;
        }
        return .f5;
    }

    pub fn voiceLabel(self: Bindings) ?[]const u8 {
        return if (self.voice == .off) null else self.voice.label();
    }

    pub fn fleetLabel(self: Bindings) []const u8 {
        return self.fleet().label();
    }

    pub fn opensFleet(self: Bindings, key: tui.editor.Key) bool {
        return self.fleet() == (Shortcut.fromKey(key) orelse return false);
    }

    pub fn retryStopKey(self: Bindings) []const u8 {
        return if (self.stop_turn == .escape) "escape" else self.label(.stop_turn);
    }

    pub fn label(self: Bindings, action: Action) []const u8 {
        return self.get(action).label();
    }

    pub fn matches(self: Bindings, action: Action, key: tui.editor.Key) bool {
        return self.get(action) == (Shortcut.fromKey(key) orelse return false);
    }

    fn fromJson(obj: std.json.Value) !Bindings {
        if (obj != .object) return error.InvalidKeybindings;
        var keys: Bindings = .{};
        inline for (std.enums.values(Action)) |action| {
            if (obj.object.get(@tagName(action))) |v| {
                if (v != .string) return error.InvalidKeybindings;
                const shortcut = std.meta.stringToEnum(Shortcut, v.string) orelse return error.InvalidKeybindings;
                if (!shortcut.allowed(action)) return error.InvalidKeybindings;
                @field(keys, @tagName(action)) = shortcut;
            }
        }
        for (action_list) |action| {
            if (keys.owner(keys.get(action), action) != null) return error.ShortcutInUse;
        }
        return keys;
    }

    pub fn load(a: std.mem.Allocator, path: ?[]const u8) !Bindings {
        const target = path orelse return .{};
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const root = (try settings.readSettings(arena.allocator(), target)) orelse return .{};
        return fromJson(root);
    }

    fn assign(self: *Bindings, a: std.mem.Allocator, path: []const u8, action: Action, shortcut: Shortcut) !void {
        if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(iog.get(), dir);
        const Edit = struct {
            action: Action,
            shortcut: Shortcut,
            result: *Bindings,

            pub fn apply(edit: @This(), arena: std.mem.Allocator, root: *std.json.Value) !void {
                var latest = try fromJson(root.*);
                if (!edit.shortcut.allowed(edit.action)) return error.InvalidKeybindings;
                if (latest.owner(edit.shortcut, edit.action) != null) return error.ShortcutInUse;
                switch (edit.action) {
                    .command_center => latest.command_center = edit.shortcut,
                    .stop_turn => latest.stop_turn = edit.shortcut,
                    .voice => latest.voice = edit.shortcut,
                }
                try root.object.put(arena, @tagName(edit.action), .{ .string = @tagName(edit.shortcut) });
                edit.result.* = latest;
            }
        };
        var latest: Bindings = undefined;
        try settings.modifyFile(a, path, Edit{ .action = action, .shortcut = shortcut, .result = &latest });
        self.* = latest;
    }
};

const action_list = std.enums.values(Action);
const voice_choices = [_]Shortcut{ .alt_m, .alt_i, .alt_s, .f5, .f6, .f7, .f8, .off };
const voice_rows = blk: {
    var labels: [voice_choices.len][]const u8 = undefined;
    for (voice_choices, &labels) |shortcut, *label| label.* = shortcut.label();
    break :blk labels;
};
const normal_hint = "Enter edit  R reset  Esc";
const capture_hint = "F5-F8  R reset  Esc back";

pub const Panel = struct {
    alloc: std.mem.Allocator,
    bindings: *Bindings,
    path: ?[]const u8,
    capture: ?Action = null,

    fn replace(self: *Panel, ui: *tui.Ui, next: ?Overlay) void {
        if (ui.ov) |*old| old.deinit(self.alloc);
        ui.ov = next;
    }

    pub fn open(self: *Panel, ui: *tui.Ui) !void {
        try self.menu(ui, .command_center);
    }

    fn menu(self: *Panel, ui: *tui.Ui, selected: Action) !void {
        const rows = try self.alloc.alloc([]u8, action_list.len);
        var filled: usize = 0;
        errdefer {
            for (rows[0..filled]) |row| self.alloc.free(row);
            self.alloc.free(rows);
        }
        for (action_list, rows) |action, *row| {
            row.* = try std.fmt.allocPrint(self.alloc, "{s}  {s}", .{ action.title(), self.bindings.label(action) });
            filled += 1;
        }
        var overlay = Overlay.initDyn(rows, "Keyboard shortcuts", .keys);
        overlay.hint = normal_hint;
        overlay.sel = @backingInt(selected);
        self.replace(ui, overlay);
        self.capture = null;
    }

    pub fn openVoice(self: *Panel, ui: *tui.Ui) void {
        self.beginCapture(ui, .voice);
    }

    fn beginCapture(self: *Panel, ui: *tui.Ui, action: Action) void {
        var overlay = if (action == .voice)
            Overlay.init(&voice_rows, std.mem.indexOfScalar(Shortcut, &voice_choices, self.bindings.voice) orelse 0)
        else
            Overlay.init(&.{"Choose a shortcut"}, 0);
        overlay.kind = .keys;
        overlay.title = action.title();
        overlay.hint = if (action == .voice) "Enter save  R reset  Esc" else capture_hint;
        self.replace(ui, overlay);
        self.capture = action;
    }

    fn save(self: *Panel, ui: *tui.Ui, action: Action, shortcut: Shortcut) !void {
        const path = self.path orelse {
            ui.ov.?.hint = "No profile directory available. Esc: back";
            return;
        };
        self.bindings.assign(self.alloc, path, action, shortcut) catch |err| {
            if (err == error.OutOfMemory) return err;
            ui.ov.?.hint = switch (err) {
                error.ShortcutInUse => "Already assigned. Try again.",
                error.WouldBlock => "Another PZ is saving shortcuts. Try again.",
                else => "Save failed. Check the keybindings file and its permissions.",
            };
            return;
        };
        try self.menu(ui, action);
        ui.ov.?.hint = "Saved  Enter edit  Esc back";
    }

    pub fn key(self: *Panel, ui: *tui.Ui, input: tui.editor.Key) !void {
        if (input == .ctrl_c) {
            self.capture = null;
            self.replace(ui, null);
            return;
        }
        if (self.capture) |action| {
            if (action == .voice) switch (input) {
                .up, .ctrl_p => return ui.ov.?.up(),
                .down, .ctrl_n => return ui.ov.?.down(),
                .enter => return self.save(ui, action, voice_choices[ui.ov.?.sel]),
                else => {},
            };
            switch (input) {
                .esc => return self.menu(ui, action),
                .char => |cp| if (cp == 'r' or cp == 'R') return self.save(ui, action, (Bindings{}).get(action)),
                else => {},
            }
            if (Shortcut.fromKey(input)) |shortcut| {
                if (shortcut.allowed(action)) return self.save(ui, action, shortcut);
            }
            ui.ov.?.hint = if (action == .voice)
                "Choose a listed key or Off"
            else
                "Choose F5-F8. R: restore default   Esc: back";
            return;
        }
        const action = action_list[ui.ov.?.sel];
        switch (input) {
            .up => ui.ov.?.up(),
            .down => ui.ov.?.down(),
            .enter => self.beginCapture(ui, action),
            .char => |cp| if (cp == 'r' or cp == 'R') try self.save(ui, action, (Bindings{}).get(action)),
            .esc => self.replace(ui, null),
            else => {},
        }
    }
};

test "shortcut editor atomically merges sessions, refuses collisions and preserves malformed files" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const path = (try pathAlloc(a, null, dir)).?;
    defer a.free(path);
    var first = try Bindings.load(a, path);
    var second = first;
    try first.assign(a, path, .command_center, .f5);
    try std.testing.expectError(error.ShortcutInUse, second.assign(a, path, .stop_turn, .f5));
    try std.testing.expect(second.matches(.stop_turn, .esc));
    try second.assign(a, path, .stop_turn, .f6);
    try std.testing.expect(second.matches(.command_center, .f5));
    try first.assign(a, path, .command_center, .left);
    try std.testing.expect(first.matches(.stop_turn, .f6));
    try second.assign(a, path, .stop_turn, .escape);
    try std.testing.expect((try Bindings.load(a, path)).matches(.command_center, .left));
    try std.testing.expect((try Bindings.load(a, path)).matches(.stop_turn, .esc));

    const malformed = "incomplete json";
    try std.Io.Dir.cwd().writeFile(iog.get(), .{ .sub_path = path, .data = malformed });
    try std.testing.expectError(error.SyntaxError, first.assign(a, path, .command_center, .f5));
    const unchanged = try std.Io.Dir.cwd().readFileAlloc(iog.get(), path, a, .limited(512));
    defer a.free(unchanged);
    try std.testing.expectEqualStrings(malformed, unchanged);
}

test "shortcut editor keyboard capture rejects occupied keys and resets the selected binding" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const path = (try pathAlloc(a, dir, null)).?;
    defer a.free(path);
    var ui = try tui.Ui.init(a, 80, 24, "fixture", "fixture");
    defer ui.deinit();
    var bindings: Bindings = .{};
    var panel: Panel = .{ .alloc = a, .path = path, .bindings = &bindings };
    try panel.open(&ui);
    try panel.key(&ui, .enter);
    try panel.key(&ui, .ctrl_a);
    try std.testing.expect(std.mem.startsWith(u8, ui.ov.?.hint.?, "Choose F5"));
    try panel.key(&ui, .f5);
    try panel.key(&ui, .down);
    try panel.key(&ui, .enter);
    try panel.key(&ui, .f5);
    try std.testing.expect(std.mem.startsWith(u8, ui.ov.?.hint.?, "Already assigned"));
    try panel.key(&ui, .f8);
    try std.testing.expect(bindings.matches(.stop_turn, .f8));
    try panel.key(&ui, .{ .char = 'r' });
    try std.testing.expect(bindings.matches(.stop_turn, .esc));
    try panel.key(&ui, .up);
    try panel.key(&ui, .enter);
    try panel.key(&ui, .esc);
    try std.testing.expect(bindings.matches(.command_center, .f5));
    try panel.key(&ui, .esc);
    try std.testing.expect(ui.ov == null);
}

test "PZZ fleet reserves a free key without changing stop or command center" {
    var bindings = Bindings{};
    try std.testing.expect(bindings.opensFleet(.f6));
    bindings.stop_turn = .f6;
    try std.testing.expect(!bindings.opensFleet(.f6));
    try std.testing.expectEqualStrings("F7", bindings.fleetLabel());
    bindings.command_center = .f7;
    try std.testing.expect(bindings.opensFleet(.f8));
    try std.testing.expect(bindings.matches(.command_center, .f7));
    try std.testing.expect(bindings.matches(.stop_turn, .f6));
}

test "VOICE-KEY keyboard editor exposes dictation and offers a choice without pressing a function key" {
    const a = std.testing.allocator;
    var ui = try tui.Ui.init(a, 72, 20, "m", "p");
    defer ui.deinit();
    var bindings: Bindings = .{};
    var panel: Panel = .{ .alloc = a, .bindings = &bindings, .path = null };
    try panel.open(&ui);
    try std.testing.expectEqual(3, ui.ov.?.dyn_items.?.len);
    try panel.key(&ui, .down);
    try panel.key(&ui, .down);
    try std.testing.expectEqualStrings("Dictation shortcut  Alt+M", ui.ov.?.dyn_items.?[2]);
    try panel.key(&ui, .enter);
    try std.testing.expectEqualStrings("Dictation shortcut", ui.ov.?.title);
    try std.testing.expectEqualStrings("Alt+I", ui.ov.?.items[1]);
    try panel.key(&ui, .esc);
    try panel.key(&ui, .esc);
    try std.testing.expect(ui.ov == null);
}

test "VOICE-KEY rebind on disk respects other sessions and never hides the fleet" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const path = (try pathAlloc(a, dir, null)).?;
    defer a.free(path);
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "pz-keybindings.json",
        .data = "{\"stop_turn\":\"f6\",\"other\":\"preserve-me\"}",
    });
    var first = try Bindings.load(a, path);
    try std.testing.expect(first.matches(.voice, .alt_m));
    try std.testing.expect(!first.matches(.voice, .f9));
    var second = first;
    try first.assign(a, path, .command_center, .f7);
    try std.testing.expectError(error.ShortcutInUse, second.assign(a, path, .voice, .f7));
    try std.testing.expect(second.matches(.voice, .alt_m));
    try second.assign(a, path, .voice, .f8);
    try std.testing.expect(second.matches(.command_center, .f7));
    try std.testing.expect(second.matches(.stop_turn, .f6));
    try std.testing.expect(second.matches(.voice, .f8));
    try std.testing.expect(second.opensFleet(.f5));
    try std.testing.expect(!second.opensFleet(.f8));
    try std.testing.expectError(error.ShortcutInUse, first.assign(a, path, .stop_turn, .f8));
    try std.testing.expectError(error.InvalidKeybindings, first.assign(a, path, .voice, .escape));
    const saved = try Bindings.load(a, path);
    try std.testing.expectEqualStrings("F8", saved.voiceLabel().?);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(iog.get(), path, a, .limited(512));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "preserve-me") != null);
}

test "VOICE-KEY arrows can disable and reset dictation without an assigned chord" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const path = (try pathAlloc(a, null, dir)).?;
    defer a.free(path);
    var ui = try tui.Ui.init(a, 52, 18, "m", "p");
    defer ui.deinit();
    var bindings: Bindings = .{};
    var panel: Panel = .{ .alloc = a, .bindings = &bindings, .path = path };
    panel.openVoice(&ui);
    try panel.key(&ui, .f9);
    try std.testing.expect(panel.capture == .voice);
    try std.testing.expect(bindings.matches(.voice, .alt_m));
    try panel.key(&ui, .up);
    try std.testing.expectEqualStrings("Off", ui.ov.?.items[ui.ov.?.sel]);
    try panel.key(&ui, .enter);
    try std.testing.expect(bindings.voiceLabel() == null);
    try std.testing.expect((try Bindings.load(a, path)).voiceLabel() == null);
    try panel.key(&ui, .enter);
    try panel.key(&ui, .down);
    try panel.key(&ui, .esc);
    try std.testing.expect(bindings.voiceLabel() == null);
    try panel.key(&ui, .{ .char = 'R' });
    try std.testing.expect(bindings.matches(.voice, .alt_m));
    try std.testing.expect((try Bindings.load(a, path)).matches(.voice, .alt_m));
    try panel.key(&ui, .enter);
    try panel.key(&ui, .alt_s);
    try std.testing.expectEqualStrings("Alt+S", (try Bindings.load(a, path)).voiceLabel().?);
    try panel.key(&ui, .ctrl_c);
    try std.testing.expect(ui.ov == null);
}

test "VOICE-KEY a short or resized chooser keeps Off selected and its controls visible" {
    const a = std.testing.allocator;
    const Frame = @import("../modes/tui/frame.zig").Frame;
    var ui = try tui.Ui.init(a, 80, 20, "m", "p");
    defer ui.deinit();
    var bindings: Bindings = .{ .voice = .off };
    var panel: Panel = .{ .alloc = a, .bindings = &bindings, .path = null };
    panel.openVoice(&ui);
    for ([_]usize{ 20, 7, 9 }) |height| {
        var frm = try Frame.init(a, 32, height);
        defer frm.deinit(a);
        try ui.ov.?.render(&frm);
        var choice = false;
        var controls = false;
        for (0..height) |y| {
            var row: [32]u8 = undefined;
            for (&row, 0..) |*c, x| {
                const cp = (try frm.cell(x, y)).cp;
                c.* = if (cp <= 0x7f) @intCast(cp) else '?';
            }
            if (std.mem.indexOf(u8, &row, "> Off") != null) choice = true;
            if (std.mem.indexOf(u8, &row, "Enter") != null and std.mem.indexOf(u8, &row, "Esc") != null) controls = true;
        }
        try std.testing.expect(choice);
        try std.testing.expect(controls);
    }
}
