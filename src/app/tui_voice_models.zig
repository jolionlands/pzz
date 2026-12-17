//! The composer owns this picker. All file access, speech and downloads run
//! in the short-lived helper, never in a model turn or a key handler.
const std = @import("std");
const wire = @import("voice_pipe.zig");
const Ui = @import("../modes/tui/harness.zig").Ui;
const Overlay = @import("../modes/tui/overlay.zig").Overlay;
const Key = @import("../modes/tui/editor.zig").Key;
const wc = @import("../modes/tui/wcwidth.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const fmt = std.fmt.allocPrint;
const testing = std.testing;
const keys = @import("tui_keys.zig");

pub const Session = Picker(wire.Management);
const Mode = enum { menu, confirm, working };
const Choice = union(enum) {
    record,
    reply,
    preview,
    source,
    refresh,
    defaults,
    shortcut,
    reset,
    model: Model,
};
const required = "Use /voice to choose a model, /voice record to dictate or /voice speak to read the last reply.";
const too_long = "Choose a shorter passage with /voice say <text> (up to 1024 bytes).";
const too_small = "Widen the terminal to show voice choices and controls.";
const State = enum { active, installed, available, update };

fn validId(value: []const u8) bool {
    if (value.len == 0 or value.len > 40) return false;
    for (value) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

const Model = struct {
    kind: enum { stt, tts },
    id: []const u8,
    state: State,
    bytes: u64,
    name: []const u8,
    engine: []const u8,
    pin: []const u8,

    fn parse(row: []const u8) !Model {
        const bad = error.VoiceProtocol;
        var parts = std.mem.splitScalar(u8, row, '\t');
        const kind = parts.next() orelse return bad;
        const id = parts.next() orelse return bad;
        const state = parts.next() orelse return bad;
        const bytes = std.fmt.parseInt(u64, parts.next() orelse return bad, 10) catch return bad;
        const name = parts.next() orelse return bad;
        const engine = parts.next() orelse return bad;
        const pin = parts.next() orelse return bad;
        if (parts.next() != null or !validId(id) or !validId(engine) or name.len == 0 or name.len > 80 or
            bytes > 128 * 1024 * 1024 or pin.len != 64) return bad;
        for (pin) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return bad;
        return .{
            .kind = if (eql(u8, kind, "stt")) .stt else if (eql(u8, kind, "tts")) .tts else return bad,
            .id = id,
            .state = std.meta.stringToEnum(State, state) orelse return bad,
            .name = name,
            .engine = engine,
            .bytes = bytes,
            .pin = pin,
        };
    }

    fn size(self: Model, a: Allocator) ![]const u8 {
        if (self.bytes == 0) return "built in";
        if (self.bytes < 1_000_000) return fmt(a, "{d} KB", .{(self.bytes + 999) / 1000});
        const tenths = (self.bytes + 50_000) / 100_000;
        return fmt(a, "{d}.{d} MB", .{ tenths / 10, tenths % 10 });
    }

    fn label(self: Model, a: Allocator, width: usize) ![]const u8 {
        const space = "                                ";
        return fmt(a, "{s}  {s} {s}{s}  {s:>8}  {s}", .{
            if (self.kind == .stt) @as([]const u8, "STT") else "TTS",
            switch (self.state) {
                .active => @as([]const u8, "active   "),
                .installed => "saved    ",
                .available => "download ",
                .update => "update   ",
            },
            self.name,
            space[0..width -| wc.strwidth(self.name)],
            try self.size(a),
            self.id,
        });
    }
};

fn Panel(comptime Child: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        mode: Mode = .menu,
        width: usize = 0,
        prompt: ?struct { title: []const u8, detail: []const u8, hint: []const u8 } = null,
        child: ?Child = null,
        items: std.ArrayList(Choice) = .empty,
        line: []const u8 = "",
        kind: []const u8 = "",
        install: ?[]const u8 = null,
        local_catalog: bool = false,
        until: i64 = 0,
        remaining: i64 = 0,
        hint_buf: [48]u8 = undefined,
        discard: bool = false,

        fn a(self: *@This()) Allocator {
            return self.arena.allocator();
        }
    };
}

fn dismiss(ui: *Ui) void {
    if (ui.ov) |*ov| {
        if (ov.kind != .voice) return;
        ov.deinit(ui.alloc);
        ui.ov = null;
    }
}

// The overlay owns rows. Labels, actions and the request live through this
// one foreground operation only, even if the next action needs another job.
fn show(ui: *Ui, title: []const u8, labels: []const []const u8, hint: []const u8) !void {
    const a = ui.alloc;
    var rows: std.ArrayList([]u8) = .empty;
    errdefer {
        for (rows.items) |line| a.free(line);
        rows.deinit(a);
    }
    try rows.ensureTotalCapacity(a, labels.len);
    for (labels) |label| rows.appendAssumeCapacity(try a.dupe(u8, label));
    dismiss(ui);
    ui.ov = Overlay.initDyn(try rows.toOwnedSlice(a), title, .voice);
    ui.ov.?.hint = hint;
}

fn Picker(comptime Child: type) type {
    return struct {
        const Self = @This();
        const Page = Panel(Child);
        page: ?*Page = null,
        offline: bool = false,
        keys_panel: ?*keys.Panel = null,
        allow_keys: bool = false,

        fn shortcuts(self: *const Self) keys.Bindings {
            return if (self.keys_panel) |panel| panel.bindings.* else .{};
        }

        fn editShortcut(self: *Self, ui: *Ui) !void {
            self.close(ui);
            if (!self.allow_keys) return ui.tr.infoText("blocked by policy: /settings");
            const panel = self.keys_panel orelse return ui.tr.infoText("Open /keys to edit the dictation shortcut.");
            panel.openVoice(ui);
        }

        pub fn active(self: *const Self) bool {
            return self.page != null;
        }

        pub fn close(self: *Self, ui: *Ui) void {
            const p = self.page orelse return;
            self.page = null;
            dismiss(ui);
            if (p.child) |*job| job.deinit();
            if (std.mem.startsWith(u8, p.line, "say ")) std.crypto.secureZero(u8, @constCast(p.line));
            p.arena.deinit();
            ui.alloc.destroy(p);
        }

        pub fn end(self: *Self, ui: *Ui, message: []const u8) !void {
            defer self.close(ui);
            try ui.tr.infoText(message);
        }

        fn failure(self: *Self, ui: *Ui, err: anyerror) !void {
            return self.end(ui, switch (err) {
                error.VoicePackMissing => "Voice pack missing. Install the voice folder beside pz. See docs/voice.md.",
                error.VoiceProtocol => "Invalid voice reply. Install the matching voice pack and check the model registry.",
                else => "Voice helper stopped. Check the voice pack and the selected audio device.",
            });
        }

        pub fn start(self: *Self, ui: *Ui, allowed: bool, busy: bool, now: i64, buffered: bool) !void {
            if (self.active() or ui.ov != null or ui.ed.searchingHistory()) return;
            if (!allowed) return ui.tr.infoText("blocked by policy: /voice");
            if (busy) return ui.tr.infoText("Wait for the current turn to finish before opening voice controls.");
            if (ui.frm.w < 32 or ui.frm.h < 7) return ui.tr.infoText(too_small);
            const line = std.mem.trim(u8, ui.editorText(), " \t");
            if (ui.ed.hasPastes() or ui.ed.loginDraft() or std.mem.indexOfAny(u8, line, "\r\n") != null or
                !(eql(u8, line, "/voice") or std.mem.startsWith(u8, line, "/voice "))) return ui.tr.infoText(required);
            const raw = std.mem.trim(u8, line["/voice".len..], " \t");
            if (raw.len > 3072) return ui.tr.infoText("Voice command too long.");
            if (raw.len > 0) wire.validateText(raw) catch return ui.tr.infoText("Use a single line of plain text for voice controls.");
            const p = try ui.alloc.create(Page);
            p.* = .{ .arena = std.heap.ArenaAllocator.init(ui.alloc), .discard = buffered };
            self.page = p;
            errdefer self.close(ui);
            const cmd = try p.a().dupe(u8, raw);
            ui.ed.clear();
            ui.picker = null;
            ui.arg_src = null;
            ui.clearPathItems();
            if (cmd.len == 0 or eql(u8, cmd, "models") or eql(u8, cmd, "list"))
                return self.launch(ui, "list", "Loading voices", now);
            if (eql(u8, cmd, "key")) return self.editShortcut(ui);
            if (eql(u8, cmd, "speak")) return self.readReply(ui, now);
            if (std.mem.startsWith(u8, cmd, "say ")) return self.say(ui, cmd[4..], now);
            if (eql(u8, cmd, "refresh")) return self.launch(ui, cmd, "Refreshing registry", now);
            if (eql(u8, cmd, "registry")) return self.editSource(ui);
            if (eql(u8, cmd, "registry default")) return self.launch(ui, cmd, "Restoring built-in registry", now);
            if (std.mem.startsWith(u8, cmd, "registry ")) {
                const source = std.mem.trim(u8, cmd[9..], " ");
                if (!std.mem.startsWith(u8, source, "https://") and !std.fs.path.isAbsolute(source))
                    return self.end(ui, "Use /voice registry <HTTPS URL or absolute file path> or /voice registry default.");
                if (self.offline and std.mem.startsWith(u8, source, "https://"))
                    return self.end(ui, "offline: voice registry downloads are off. Choose a local file.");
                return self.confirm(ui, cmd, "Trust this registry?", source, "Enter  Trust    Esc  Cancel");
            }
            if (eql(u8, cmd, "reset") or eql(u8, cmd, "reset stt") or eql(u8, cmd, "reset tts"))
                return self.launch(ui, cmd, "Restoring voice defaults", now);
            if (std.mem.startsWith(u8, cmd, "install ") and validId(cmd[8..])) {
                p.install = cmd[8..];
                return self.launch(ui, "list", "Checking model", now);
            }
            if (std.mem.startsWith(u8, cmd, "use ") and validId(cmd[4..]))
                return self.launch(ui, cmd, "Selecting voice", now);
            return self.end(ui, required);
        }

        fn editSource(self: *Self, ui: *Ui) !void {
            self.close(ui);
            try ui.ed.setText("/voice registry ");
            try ui.tr.infoText("Enter an HTTPS URL, an absolute JSON path or default.");
        }

        fn readReply(self: *Self, ui: *Ui, now: i64) !void {
            const text = ui.lastResponseText() orelse return self.end(ui, "There is no assistant reply to read yet.");
            return self.say(ui, text, now);
        }

        fn say(self: *Self, ui: *Ui, text: []const u8, now: i64) !void {
            const a = self.page.?.a();
            var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
            var line: std.ArrayList(u8) = .empty;
            try line.appendSlice(a, "say");
            while (words.next()) |word| {
                if (word.len > 1024 or line.items.len + 1 + word.len > 1028) return self.end(ui, too_long);
                try line.append(a, ' ');
                try line.appendSlice(a, word);
            }
            if (line.items.len <= 4) return self.end(ui, too_long);
            wire.validateText(line.items) catch return self.end(ui, "Choose a plain-text passage to read.");
            return self.launch(ui, line.items, "Speaking", now);
        }

        fn status(self: *Self, ui: *Ui, now: i64) !void {
            const p = self.page.?;
            p.remaining = @divTrunc((p.until -| now) +| 999, 1000);
            const hint = try std.fmt.bufPrint(&p.hint_buf, "{d}s left   Esc  Cancel", .{p.remaining});
            try show(ui, "Voice", &.{p.kind}, hint);
        }

        fn launch(self: *Self, ui: *Ui, request: []const u8, what: []const u8, now: i64) !void {
            const p = self.page.?;
            p.mode = .working;
            p.line = request;
            p.kind = what;
            p.until = now +| if (eql(u8, request, "list")) @as(i64, 10_000) else 120_000;
            // Local catalogs can reference remote weights. The helper must
            // check at fetch time, even after a catalog changes on disk.
            const scoped = self.offline and (eql(u8, request, "refresh") or
                std.mem.startsWith(u8, request, "install ") or std.mem.startsWith(u8, request, "registry "));
            if (scoped and request.len > 3072 - "offline ".len) return self.end(ui, "Voice command too long.");
            const line = if (scoped) try fmt(p.a(), "offline {s}", .{request}) else request;
            p.child = Child.start(ui.alloc, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.failure(ui, err),
            };
            try self.status(ui, now);
        }

        fn confirm(self: *Self, ui: *Ui, request: []const u8, title: []const u8, detail: []const u8, hint: []const u8) !void {
            const p = self.page.?;
            p.mode = .confirm;
            p.line = request;
            p.prompt = .{ .title = title, .detail = detail, .hint = hint };
            try self.wrapPrompt(ui);
        }

        fn wrapPrompt(self: *Self, ui: *Ui) !void {
            const p = self.page.?;
            const prompt = p.prompt.?;
            p.width = ui.frm.w;
            const width = @max(1, p.width -| 10);
            const wide_title = wc.strwidth(prompt.title) > width;
            // show copies the rows. Release scratch space on every resize.
            var arena = std.heap.ArenaAllocator.init(ui.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const content = if (wide_title) try fmt(a, "{s}  {s}", .{ prompt.title, prompt.detail }) else prompt.detail;
            var lines: std.ArrayList([]const u8) = .empty;
            var left: usize = 0;
            var used: usize = 0;
            const view = std.unicode.Utf8View.init(content) catch return self.failure(ui, error.VoiceProtocol);
            var it = view.iterator();
            while (it.nextCodepointSlice()) |part| {
                const size = wc.strwidth(part);
                const offset = it.i - part.len;
                if (used + size > width and offset > left) {
                    try lines.append(a, content[left..offset]);
                    left = offset;
                    used = 0;
                }
                used += size;
            }
            try lines.append(a, content[left..]);
            try show(ui, if (wide_title) "Install model?" else prompt.title, lines.items, prompt.hint);
        }

        fn choose(self: *Self, ui: *Ui, model: Model, install: bool, now: i64) !void {
            const a = self.page.?.a();
            const download = install or model.state == .available or model.state == .update;
            const cmd = try fmt(a, "{s} {s} {s}", .{ if (download) @as([]const u8, "install") else "use", model.id, model.pin });
            if (!download) return self.launch(ui, cmd, "Selecting voice", now);
            if (self.offline and !self.page.?.local_catalog)
                return self.end(ui, "offline: voice downloads are off. Choose a saved model.");
            const title = try fmt(a, "{s} {s}?", .{ if (self.offline) @as([]const u8, "Install") else "Download", model.id });
            const detail = try fmt(a, "{s}  {s}  {s}", .{ try model.size(a), model.name, model.engine });
            try self.confirm(ui, cmd, title, detail, "Enter  Install   Esc  Cancel");
        }

        fn menu(self: *Self, ui: *Ui, rows: []const u8, now: i64) !void {
            const p = self.page.?;
            const a = p.a();
            var models: std.ArrayList(Model) = .empty;
            var lines = std.mem.splitScalar(u8, rows, '\n');
            var source: ?[]const u8 = null;
            while (lines.next()) |row| {
                if (std.mem.startsWith(u8, row, "registry\t")) {
                    const origin = row["registry\t".len..];
                    if (source != null or origin.len == 0 or origin.len > 80 or std.mem.indexOfScalar(u8, origin, '\t') != null)
                        return error.VoiceProtocol;
                    source = origin;
                    continue;
                }
                if (models.items.len >= 64) return error.VoiceProtocol;
                const model = try Model.parse(row);
                for (models.items) |other| if (eql(u8, model.id, other.id)) return error.VoiceProtocol;
                try models.append(a, model);
            }
            if (models.items.len == 0) return error.VoiceProtocol;
            p.local_catalog = eql(u8, source orelse "", "local file");
            if (p.install) |id| {
                for (models.items) |model| {
                    if (eql(u8, model.id, id)) return self.choose(ui, model, true, now);
                }
                return self.end(ui, "Unknown voice model. Open /voice to see the available IDs.");
            }
            var labels: std.ArrayList([]const u8) = .empty;
            const dictate = if (self.shortcuts().voiceLabel()) |key_label|
                try fmt(a, "Dictate a draft  ({s})", .{key_label})
            else
                "Dictate a draft";
            try labels.appendSlice(a, &.{ dictate, "Speak last reply" });
            try p.items.appendSlice(a, &.{ .record, .reply });
            var name_width: usize = 0;
            for (models.items) |m| name_width = @max(name_width, wc.strwidth(m.name));
            name_width = @min(name_width, 32, ui.frm.w -| 40);
            inline for (.{ .stt, .tts }) |direction| {
                for (models.items) |model| {
                    if (model.kind != direction) continue;
                    try labels.append(a, try model.label(a, name_width));
                    try p.items.append(a, .{ .model = model });
                }
            }
            try labels.appendSlice(a, &.{ "Try selected voice", "Set registry URL or JSON file..." });
            try p.items.appendSlice(a, &.{ .preview, .source });
            if (source) |origin| {
                try labels.append(a, try fmt(a, "Refresh registry  ({s})", .{origin}));
                try labels.append(a, "Use built-in registry only");
                try p.items.appendSlice(a, &.{ .refresh, .defaults });
            }
            try labels.append(a, try fmt(a, "Dictation shortcut ({s})", .{self.shortcuts().label(.voice)}));
            try p.items.append(a, .shortcut);
            try labels.append(a, "Restore default voices");
            try p.items.append(a, .reset);
            p.mode = .menu;
            p.width = ui.frm.w;
            try show(ui, if (self.offline) "Voice  /  Offline" else "Voice  /  Models", labels.items, menuHint(p.width));
        }

        fn menuHint(width: usize) []const u8 {
            const full = "Up/Down  Move    Enter  Choose    K  Shortcut    Esc  Close";
            return if (width < full.len + 4) "K Key  Enter OK  Esc Back" else full;
        }

        // Returning true transfers the keyboard to dictation. Enter on a row
        // never falls through to normal command or prompt submission.
        pub fn key(self: *Self, ui: *Ui, k: Key, now: i64, buffered: bool) !bool {
            const p = self.page orelse return false;
            if (k == .esc or k == .ctrl_c or k == .ctrl_d) {
                if (p.mode == .menu) self.close(ui) else try self.end(ui, "Voice cancelled.");
                return false;
            }
            if (p.discard) {
                p.discard = buffered;
                return false;
            }
            if (p.mode == .working) return false;
            if (p.mode == .confirm) {
                // Wait for the full target to be drawn at the new width before approval.
                if (p.width != ui.frm.w) return false;
                if (k == .up or k == .ctrl_p) ui.ov.?.up();
                if (k == .down or k == .ctrl_n) ui.ov.?.down();
                if (k == .enter) {
                    const what = if (std.mem.startsWith(u8, p.line, "install ")) "Downloading model" else "Saving registry";
                    try self.launch(ui, p.line, what, now);
                }
                return false;
            }
            if (self.shortcuts().matches(.voice, k)) {
                self.close(ui);
                return true;
            }
            const ov = &ui.ov.?;
            switch (k) {
                .up, .ctrl_p => ov.up(),
                .down, .ctrl_n => ov.down(),
                .char => |c| if (c == 'k' or c == 'K') try self.editShortcut(ui),
                .enter => {
                    p.discard = buffered;
                    switch (p.items.items[ov.sel]) {
                        .record => {
                            self.close(ui);
                            return true;
                        },
                        .reply => try self.readReply(ui, now),
                        .preview => try self.say(ui, "Hello. This is your selected voice.", now),
                        .source => try self.editSource(ui),
                        .shortcut => try self.editShortcut(ui),
                        .refresh => try self.launch(ui, "refresh", "Refreshing registry", now),
                        .defaults => try self.launch(ui, "registry default", "Restoring built-in registry", now),
                        .reset => try self.launch(ui, "reset", "Restoring voice defaults", now),
                        .model => |m| try self.choose(ui, m, false, now),
                    }
                },
                else => {},
            }
            return false;
        }

        pub fn tick(self: *Self, ui: *Ui, now: i64, buffered: bool) !bool {
            const p = self.page orelse return false;
            if (!buffered) p.discard = false;
            if (p.mode != .working) {
                if (p.width == ui.frm.w) return false;
                if (p.mode == .confirm) {
                    p.discard = buffered;
                    try self.wrapPrompt(ui);
                } else {
                    p.width = ui.frm.w;
                    ui.ov.?.hint = menuHint(p.width);
                }
                return true;
            }
            if (now >= p.until) {
                try self.end(ui, "Voice timed out. Check the registry or audio device and retry.");
                return true;
            }
            const result = p.child.?.poll() catch |err| {
                try self.failure(ui, err);
                return true;
            };
            if (result) |r| {
                if (!r.ok or !eql(u8, p.line, "list")) {
                    try self.end(ui, r.body);
                } else {
                    const rows = try p.a().dupe(u8, r.body);
                    p.child.?.deinit();
                    p.child = null;
                    p.discard = buffered;
                    self.menu(ui, rows, now) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => try self.failure(ui, err),
                    };
                }
                return true;
            }
            if (p.remaining == @divTrunc((p.until -| now) +| 999, 1000)) return false;
            try self.status(ui, now);
            return true;
        }
    };
}

const stub_pin = "abababababababababababababababababababababababababababababababab";
const Fake = struct {
    line: []const u8,
    result: ?wire.Management.Reply = null,
    freed: ?*usize = null,

    fn start(_: Allocator, request: []const u8) !Fake {
        return .{ .line = request };
    }

    fn poll(self: *Fake) !?wire.Management.Reply {
        return self.result;
    }

    fn deinit(self: *Fake) void {
        if (self.freed) |counter| counter.* += 1;
    }
};
const Models = Picker(Fake);
const fake_list = "tts\tbeta\tavailable\t2000000\tSmall voice\tchotu-v03\t" ++ stub_pin ++
    "\nstt\talpha\tactive\t10000\tTiny ears\tmiskal-en\t" ++ stub_pin ++
    "\nstt\tgamma\tinstalled\t12300\tMore ears\tmiskal-en\t" ++ stub_pin;

test "VOICE-MODELS list is silent, groups downloaded voices, selects by fingerprint and requires a new Enter" {
    var ui = try Ui.init(testing.allocator, 82, 22, "m", "p");
    defer ui.deinit();
    var session: Models = .{};
    defer session.close(&ui);
    var closed: usize = 0;
    try ui.ed.setText("/voice");
    try session.start(&ui, true, false, 0, false);
    try testing.expectEqualStrings("list", session.page.?.child.?.line);
    session.page.?.child.?.freed = &closed;
    session.page.?.child.?.result = .{ .ok = true, .body = fake_list };
    try testing.expect(try session.tick(&ui, 10, true));
    try testing.expectEqual(1, closed);
    try testing.expect(ui.voice == null and session.page.?.mode == .menu);
    try testing.expect(!try session.key(&ui, .enter, 12, false));
    try testing.expect(session.active());
    try ui.resize(36, 9);
    try testing.expect(try session.tick(&ui, 20, false));
    try testing.expectEqualStrings("K Key  Enter OK  Esc Back", ui.ov.?.hint.?);
    for (0..4) |_| try testing.expect(!try session.key(&ui, .down, 30, true));
    try testing.expect(!try session.key(&ui, .enter, 40, true));
    try testing.expectEqualStrings("Download beta?", ui.ov.?.title);
    try testing.expect(!try session.key(&ui, .enter, 41, false));
    try testing.expect(session.page.?.child == null);
    try testing.expect(!try session.key(&ui, .enter, 50, false));
    try testing.expectEqualStrings("install beta " ++ stub_pin, session.page.?.child.?.line);
    session.page.?.child.?.freed = &closed;
    try testing.expect(!try session.key(&ui, .esc, 80, false));
    try testing.expectEqual(2, closed);
    try testing.expect(ui.ov == null and ui.voice == null and ui.ed.hist.items.len == 0);
}

test "VOICE-MODELS installed choices stay offline and the first menu item performs only a foreground handoff" {
    var ui = try Ui.init(testing.allocator, 80, 20, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    for ([_]usize{ 0, 3 }) |pos| {
        try ui.ed.setText("/voice models");
        try s.start(&ui, true, false, 0, false);
        s.page.?.child.?.result = .{ .ok = true, .body = fake_list };
        try testing.expect(try s.tick(&ui, 50, false));
        ui.ov.?.sel = pos;
        try testing.expectEqual(pos == 0, try s.key(&ui, .enter, 55, false));
        if (pos == 0) {
            try testing.expect(!s.active() and ui.ov == null and ui.voice == null);
        } else {
            try testing.expectEqualStrings("use gamma " ++ stub_pin, s.page.?.child.?.line);
        }
    }
}

test "VOICE-MODELS user approval precedes registry imports, controls keep drafts private and cancel on timeout" {
    var ui = try Ui.init(testing.allocator, 82, 22, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    const cmd = "/voice registry https://example.org/list.json";
    try ui.ed.setText(cmd);
    try s.start(&ui, false, false, 0, false);
    try s.start(&ui, true, true, 0, false);
    try testing.expect(!s.active());
    try testing.expectEqualStrings(cmd, ui.editorText());
    try s.start(&ui, true, false, 100, true);
    try testing.expect(!try s.key(&ui, .enter, 200, false));
    try testing.expect(s.page.?.child == null);
    try testing.expect(!try s.key(&ui, .enter, 250, false));
    try testing.expectEqualStrings(cmd[7..], s.page.?.child.?.line);
    var closed: usize = 0;
    s.page.?.child.?.freed = &closed;
    try testing.expect(try s.tick(&ui, 1250, false));
    try testing.expectEqual(119, s.page.?.remaining);
    try testing.expect(try s.tick(&ui, 120250, false));
    try testing.expect(!s.active() and ui.ov == null and closed == 1);
    try testing.expectEqual(0, ui.ed.hist.items.len);
    try testing.expectEqualStrings("", ui.editorText());
}

test "VOICE-MODELS a registry path wraps again after resizing before Enter can trust it" {
    var ui = try Ui.init(testing.allocator, 96, 20, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    const source = "https://example.org/voices/日本語/folder with spaces/registry-unique.json";
    try ui.ed.setText("/voice registry " ++ source);
    try s.start(&ui, true, false, 0, false);
    for ([_]usize{ 36, 42, 32, 96 }) |w| {
        try ui.resize(w, 10);
        // A key already waiting at the old dimensions cannot authorize the new view.
        try testing.expect(!try s.key(&ui, .enter, 10, false));
        try testing.expect(s.page.?.child == null);
        try testing.expect(try s.tick(&ui, 20, true));
        try testing.expect(!try s.key(&ui, .enter, 21, false));
        try testing.expect(s.page.?.child == null);
        const rows = ui.ov.?.dyn_items.?;
        var at: usize = 0;
        for (rows) |row| {
            try testing.expect(std.unicode.utf8ValidateSlice(row));
            try testing.expect(wc.strwidth(row) <= w - 10);
            try testing.expectEqualStrings(source[at..][0..row.len], row);
            at += row.len;
        }
        try testing.expectEqual(source.len, at);
        try testing.expect(!try s.tick(&ui, 21, false));
    }
    try testing.expect(!try s.key(&ui, .enter, 30, false));
    try testing.expectEqualStrings("registry " ++ source, s.page.?.child.?.line);
}

test "VOICE-MODELS registry confirmation renders the accent in a decomposed filename" {
    var ui = try Ui.init(testing.allocator, 82, 15, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    try ui.ed.setText("/voice registry https://example.org/cafe\u{301}.json");
    try s.start(&ui, true, false, 0, false);
    for ([_]usize{ 82, 32 }) |w| {
        try ui.resize(w, 15);
        _ = try s.tick(&ui, 1, false);
        try ui.ov.?.render(&ui.frm);
        var found = false;
        for (ui.frm.cells) |cell| {
            if (cell.cp == 'e' and cell.n_marks == 1 and cell.marks[0] == 0x301) found = true;
        }
        try testing.expect(found);
    }
}

test "VOICE-MODELS long install titles reflow without changing the approved model" {
    const id = "long-english-voice-with-many-characters";
    var ui = try Ui.init(testing.allocator, 90, 16, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    try ui.ed.setText("/voice install " ++ id);
    try s.start(&ui, true, false, 0, false);
    s.page.?.child.?.result = .{ .ok = true, .body = "tts\t" ++ id ++ "\tavailable\t2000000\tSmall voice\tchotu-v03\t" ++ stub_pin };
    try testing.expect(try s.tick(&ui, 1, false));
    try ui.resize(32, 7);
    try testing.expect(try s.tick(&ui, 2, false));
    try testing.expectEqualStrings("Install model?", ui.ov.?.title);
    const target = "Download " ++ id ++ "?  2.0 MB  Small voice  chotu-v03";
    var offset: usize = 0;
    for (ui.ov.?.dyn_items.?) |row| {
        try testing.expect(row.len <= 22);
        try testing.expectEqualStrings(target[offset..][0..row.len], row);
        offset += row.len;
    }
    try testing.expectEqual(target.len, offset);
    try ui.resize(90, 16);
    try testing.expect(try s.tick(&ui, 3, false));
    try testing.expectEqualStrings("Download " ++ id ++ "?", ui.ov.?.title);
    try testing.expectEqualStrings("2.0 MB  Small voice  chotu-v03", ui.ov.?.dyn_items.?[0]);
    try testing.expect(!try s.key(&ui, .enter, 4, false));
    try testing.expectEqualStrings("install " ++ id ++ " " ++ stub_pin, s.page.?.child.?.line);
}

test "VOICE-MODELS unknown IDs, multiline commands, malformed or duplicate rows cannot start a download" {
    var ui = try Ui.init(testing.allocator, 80, 20, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    for ([_][]const u8{ "/voice say one\nreset", "/voice registry http://example.org", "/voice use ../test", "/voice speak" }) |cmd| {
        try ui.ed.setText(cmd);
        try s.start(&ui, true, false, 0, false);
        try testing.expect(!s.active());
    }
    for ([_][]const u8{ "tts\tno", fake_list, fake_list ++ "\n" ++ fake_list, fake_list ++ "\nwrong" }) |reply| {
        try ui.ed.setText("/voice install delta");
        try s.start(&ui, true, false, 0, false);
        s.page.?.child.?.result = .{ .ok = true, .body = reply };
        try testing.expect(try s.tick(&ui, 20, false));
        try testing.expect(!s.active() and ui.ov == null);
    }
}

test "VOICE-MODELS offline settings protect both menu and typed requests" {
    var ui = try Ui.init(testing.allocator, 74, 21, "m", "p");
    defer ui.deinit();
    var s: Models = .{ .offline = true };
    defer s.close(&ui);
    try ui.ed.setText("/voice registry https://example.org/voices.json");
    try s.start(&ui, true, false, 0, false);
    try testing.expect(!s.active());
    try ui.ed.setText("/voice refresh");
    try s.start(&ui, true, false, 0, false);
    try testing.expectEqualStrings("offline refresh", s.page.?.child.?.line);
    s.close(&ui);
    for ([_]bool{ false, true }) |local| {
        try ui.ed.setText("/voice install beta");
        try s.start(&ui, true, false, 0, false);
        try testing.expectEqualStrings("list", s.page.?.child.?.line);
        s.page.?.child.?.result = .{ .ok = true, .body = if (local) fake_list ++ "\nregistry\tlocal file" else fake_list };
        try testing.expect(try s.tick(&ui, 1, false));
        try testing.expectEqual(local, s.active());
        if (local) {
            try testing.expect(!try s.key(&ui, .enter, 90, false));
            try testing.expectEqualStrings("offline install beta " ++ stub_pin, s.page.?.child.?.line);
        }
    }
}

test "VOICE-MODELS explicit playback reads assistant text, omits user and status blocks and never submits" {
    var ui = try Ui.init(testing.allocator, 78, 23, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    try ui.tr.append(.{ .text = "The answer.\nTwo lines." });
    try ui.tr.userText("private user text");
    try ui.tr.infoText("status");
    try ui.ed.setText("/voice speak");
    try s.start(&ui, true, false, 0, false);
    try testing.expectEqualStrings("say The answer. Two lines.", s.page.?.child.?.line);
    try testing.expect(ui.voice == null and ui.ed.hist.items.len == 0);
    try testing.expect(!try s.key(&ui, .ctrl_d, 32, false));
    try testing.expect(!s.active());
    const large: [1025]u8 = @splat('a');
    try ui.tr.append(.{ .text = &large });
    try ui.ed.setText("/voice speak");
    try s.start(&ui, true, false, 40, false);
    try testing.expect(!s.active());
}

test "VOICE-MODELS short or resized panels keep the active choice visible" {
    const a = std.testing.allocator;
    const Frame = @import("../modes/tui/frame.zig").Frame;
    var ov: Overlay = .{
        .kind = .voice,
        .items = &.{ "Record", "Play", "English", "Fast", "Speaker", "Sample", "Registry", "Defaults" },
        .title = "Voice",
        .hint = "Enter  Choose   Esc  Close",
    };
    defer ov.deinit(a);
    for (0..7) |_| ov.down();
    for ([_]usize{ 20, 7, 10 }) |height| {
        var frm = try Frame.init(a, 32, height);
        defer frm.deinit(a);
        try ov.render(&frm);
        var visible = false;
        for (0..height) |y| {
            var cells: [32]u8 = undefined;
            for (&cells, 0..) |*c, x| {
                const cp = (try frm.cell(x, y)).cp;
                c.* = if (cp <= 0x7f) @intCast(cp) else '?';
            }
            if (std.mem.indexOf(u8, &cells, "> Defaults") != null) visible = true;
        }
        try std.testing.expect(visible);
    }
}

test "VOICE-MODELS previews only on request and offers refresh only when a registry is saved" {
    var ui = try Ui.init(testing.allocator, 86, 22, "m", "p");
    defer ui.deinit();
    var s: Models = .{};
    defer s.close(&ui);
    for ([_]bool{ true, false }) |custom| {
        try ui.ed.setText("/voice");
        try s.start(&ui, true, false, 0, false);
        const rows = if (custom) fake_list ++ "\nregistry\texample.org" else fake_list;
        s.page.?.child.?.result = .{ .ok = true, .body = rows };
        try testing.expect(try s.tick(&ui, 10, false));
        try testing.expectEqual(if (custom) @as(usize, 11) else 9, s.page.?.items.items.len);
        try testing.expect(s.page.?.child == null);
        if (custom) {
            try testing.expectEqualStrings("Refresh registry  (example.org)", ui.ov.?.dyn_items.?[7]);
        }
        ui.ov.?.sel = 5;
        try testing.expect(!try s.key(&ui, .enter, 20, false));
        try testing.expectEqualStrings("say Hello. This is your selected voice.", s.page.?.child.?.line);
        try testing.expect(!try s.key(&ui, .ctrl_c, 60, false));
        try testing.expect(!s.active() and ui.voice == null);
    }
}

test "VOICE-KEY the voice menu fits the shortcut and entire hint at narrow widths" {
    const a = testing.allocator;
    var ui = try Ui.init(a, 82, 16, "m", "p");
    defer ui.deinit();
    var session: Models = .{};
    defer session.close(&ui);
    try ui.ed.setText("/voice");
    try session.start(&ui, true, false, 0, false);
    session.page.?.child.?.result = .{ .ok = true, .body = fake_list };
    try testing.expect(try session.tick(&ui, 10, false));
    try testing.expect(!try session.key(&ui, .up, 20, false));
    try testing.expect(!try session.key(&ui, .up, 30, false));
    for ([_]usize{ 32, 60, 61, 62, 63 }) |width| {
        try ui.resize(width, 16);
        try testing.expect(try session.tick(&ui, 40, false));
        try ui.ov.?.render(&ui.frm);
        var screen: [63 * 16]u8 = undefined;
        for (ui.frm.cells, 0..) |cell, i| {
            screen[i] = if (cell.cp <= 0x7f) @intCast(cell.cp) else '?';
        }
        const frame = screen[0..ui.frm.cells.len];
        try testing.expect(std.mem.indexOf(u8, frame, "> Dictation shortcut (Alt+M)") != null);
        try testing.expect(std.mem.indexOf(u8, frame, ui.ov.?.hint.?) != null);
    }
}

test "VOICE-KEY shortcut setup never launches a helper and respects voice and settings policy" {
    const a = testing.allocator;
    var ui = try Ui.init(a, 82, 22, "m", "p");
    defer ui.deinit();
    var bindings: keys.Bindings = .{ .voice = .alt_s };
    var panel: keys.Panel = .{ .alloc = a, .path = null, .bindings = &bindings };
    var s: Models = .{ .keys_panel = &panel };
    defer s.close(&ui);
    try ui.ed.setText("/voice key");
    try s.start(&ui, false, false, 0, false);
    try testing.expect(!s.active() and ui.ov == null);
    try s.start(&ui, true, false, 1, false);
    try testing.expect(!s.active() and ui.ov == null);
    s.allow_keys = true;
    try ui.ed.setText("/voice key");
    try s.start(&ui, true, false, 2, false);
    try testing.expect(!s.active() and ui.ov.?.kind == .keys);
    try testing.expectEqualStrings("Alt+S", ui.ov.?.items[ui.ov.?.sel]);
    try panel.key(&ui, .ctrl_c);
    for ([_]bool{ false, true }) |press_k| {
        try ui.ed.setText("/voice");
        try s.start(&ui, true, false, 10, false);
        s.page.?.child.?.result = .{ .ok = true, .body = fake_list };
        _ = try s.tick(&ui, 20, false);
        try testing.expectEqualStrings("Dictate a draft  (Alt+S)", ui.ov.?.dyn_items.?[0]);
        try testing.expect(!try s.key(&ui, .f9, 22, false));
        try testing.expect(!try s.key(&ui, .alt_m, 23, false));
        try testing.expect(s.active());
        if (press_k) {
            try testing.expect(!try s.key(&ui, .{ .char = 'k' }, 25, false));
            try testing.expect(!s.active() and ui.ov.?.kind == .keys);
            try panel.key(&ui, .ctrl_c);
        } else {
            try testing.expect(try s.key(&ui, .alt_s, 25, false));
            try testing.expect(!s.active() and ui.ov == null);
        }
    }
    bindings.voice = .off;
    try ui.ed.setText("/voice");
    try s.start(&ui, true, false, 30, false);
    s.page.?.child.?.result = .{ .ok = true, .body = fake_list };
    _ = try s.tick(&ui, 40, false);
    try testing.expectEqualStrings("Dictate a draft", ui.ov.?.dyn_items.?[0]);
    try testing.expect(!try s.key(&ui, .alt_s, 45, false));
    try testing.expect(try s.key(&ui, .enter, 50, false));
    try testing.expect(!s.active() and ui.ov == null and ui.ed.hist.items.len == 0);
}
