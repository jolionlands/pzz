//! A foreground, keyboard-only dictation. Processes belong to this session,
//! never to a turn, a model tool, a prompt template or the conversation log.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ui = @import("../modes/tui/harness.zig").Ui;
const Key = @import("../modes/tui/editor.zig").Key;
const Phase = @import("../modes/tui/voice.zig").Phase;
const wire = @import("voice_pipe.zig");
const Reader = @import("../modes/tui/input.zig").Reader;
const Bindings = @import("tui_keys.zig").Bindings;

pub const Session = Dictation(wire.Pipe);
pub const Trigger = enum { shortcut, command };

fn notice(err: wire.Failure) []const u8 {
    return switch (err) {
        .mic => "Voice: cannot open the default microphone. Check the input device and microphone permission.",
        .format => "Voice: unsupported microphone format. Choose a standard input device.",
        .device => "Voice: microphone disconnected or stopped responding. Check the device and retry with /voice record.",
        .silent => "Voice: no speech detected. Check the microphone and speak after Listening appears.",
        .model => "Voice: missing or damaged English model. Reinstall the voice pack.",
        .decode => "Voice: transcription failed. The draft is unchanged.",
        .protocol => "Voice: incompatible helper. Reinstall the matching voice pack.",
    };
}

fn transport(err: anyerror) []const u8 {
    return switch (err) {
        error.VoicePackMissing => "Voice pack missing. Install the voice folder beside pz and use /voice record. See docs/voice.md.",
        error.VoiceLaunchFailed => "Voice: helper failed to start. Check its permissions and reinstall the voice pack.",
        error.VoiceProtocol => notice(.protocol),
        else => "Voice: helper stopped unexpectedly. The draft is unchanged.",
    };
}

fn isCommand(s: []const u8) bool {
    const line = std.mem.trimStart(u8, s, " \t\r\n");
    return line.len != 0 and (line[0] == '/' or line[0] == '!');
}

fn Dictation(comptime Child: type) type {
    return struct {
        const Self = @This();
        bindings: *const Bindings = &.{},
        child: ?Child = null,
        until: i64 = 0,

        pub fn active(self: *const Self) bool {
            return self.child != null;
        }

        pub fn close(self: *Self, ui: *Ui) void {
            if (self.child) |*child| child.deinit();
            self.* = .{ .bindings = self.bindings };
            ui.voice = null;
        }

        fn phase(self: *Self, ui: *Ui, next: Phase, now: i64) void {
            const seconds: u8 = switch (next) {
                .opening => 10,
                .listening => 30,
                .stopping => 3,
                .decoding => 30,
                // No AVX2 or NEON. A full 30-second clip can take over
                // 90 seconds on a scalar CPU, even using three threads.
                .slow => 240,
            };
            self.until = now +| @as(i64, seconds) * 1000;
            ui.voice = .{ .phase = next, .seconds_left = seconds, .shortcut = self.bindings.voiceLabel() };
        }

        pub fn start(self: *Self, a: Allocator, ui: *Ui, trigger: Trigger, allowed: bool, busy: bool, now: i64) !void {
            if (self.active() or ui.ov != null or ui.ed.searchingHistory()) return;
            if (!allowed) return ui.tr.infoText("blocked by policy: /voice");
            if (busy) return ui.tr.infoText("Voice: wait for the current turn to finish, then try again.");
            if (ui.frm.w < 18 or ui.frm.h < 2) return ui.tr.infoText("Voice: widen the terminal to show recording controls.");
            switch (trigger) {
                .command => {
                    if (!std.mem.eql(u8, std.mem.trim(u8, ui.editorText(), " \t"), "/voice record"))
                        return ui.tr.infoText("Use /voice record or the dictation shortcut in a message.");
                    ui.ed.clear();
                },
                .shortcut => {
                    if (ui.ed.loginDraft() or isCommand(ui.ed.text()))
                        return ui.tr.infoText("Voice works in message drafts only. Finish or clear the command first.");
                    if (ui.ed.insidePasteMarker())
                        return ui.tr.infoText("Voice: move the cursor outside the paste marker first.");
                    if (ui.ed.hasPastes()) {
                        const expanded = try ui.submitText(a, ui.ed.text());
                        defer a.free(expanded);
                        if (isCommand(expanded)) return ui.tr.infoText("Voice works in message drafts only.");
                    }
                },
            }
            ui.picker = null;
            ui.arg_src = null;
            ui.clearPathItems();
            self.child = Child.start(a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return ui.tr.infoText(transport(err)),
            };
            self.phase(ui, .opening, now);
        }

        fn end(self: *Self, ui: *Ui, message: []const u8) !void {
            self.close(ui);
            try ui.tr.infoText(message);
        }

        fn finish(self: *Self, ui: *Ui, now: i64) !void {
            self.child.?.stop() catch |err| return self.end(ui, transport(err));
            self.phase(ui, .stopping, now);
        }

        pub fn key(self: *Self, ui: *Ui, k: Key, now: i64) !void {
            if (k == .esc or k == .ctrl_c or k == .ctrl_d) return self.close(ui);
            if (k != .enter and !self.bindings.matches(.voice, k)) return;
            switch (ui.voice.?.phase) {
                .opening => self.close(ui),
                .listening => try self.finish(ui, now),
                .stopping, .decoding, .slow => {},
            }
        }

        /// The regular TUI clock drives capture. Bound work per frame even if
        /// a broken helper produces an endless stream of level changes.
        pub fn tickInput(self: *Self, ui: *Ui, now: i64, reader: *const Reader) !bool {
            return self.advance(ui, now, reader.hasBufferedInput());
        }

        fn tick(self: *Self, ui: *Ui, now: i64) !bool {
            return self.advance(ui, now, false);
        }

        fn advance(self: *Self, ui: *Ui, now: i64, pending_input: bool) !bool {
            const child = if (self.child) |*c| c else return false;
            const before = ui.voice.?;
            if (now >= self.until and before.phase != .listening) {
                try self.end(ui, switch (before.phase) {
                    .opening => "Voice: microphone timed out. Check the device and microphone permission.",
                    .stopping => "Voice: microphone did not stop in time. Recording discarded.",
                    .decoding, .slow => "Voice: transcription timed out. The draft is unchanged.",
                    .listening => notice(.device),
                });
                return true;
            }
            // Finish consuming the current input batch before accepting a
            // result. A queued Enter must never become a separate submit.
            // Incomplete sequences cannot extend any phase's deadline.
            const frames: usize = if (pending_input) 0 else 24;
            for (0..frames) |_| {
                const event = (child.poll() catch |err| {
                    try self.end(ui, transport(err));
                    return true;
                }) orelse break;
                switch (event) {
                    .ready => self.phase(ui, .listening, now),
                    .level => |level| if (ui.voice.?.phase == .listening) {
                        ui.voice.?.push(level);
                    },
                    .decoding => self.phase(ui, .decoding, now),
                    .decoding_slow => self.phase(ui, .slow, now),
                    .failure => |err| {
                        try self.end(ui, notice(err));
                        return true;
                    },
                    .text => |words| {
                        defer self.close(ui);
                        // Speech can fill a draft. It cannot create a local
                        // command, invoke a shell, enqueue or submit a turn.
                        if (isCommand(words)) {
                            try ui.tr.infoText("Voice: command-like transcript discarded. Use the keyboard for commands.");
                        } else ui.ed.dictate(words) catch |err| switch (err) {
                            error.VoicePasteMarker => try ui.tr.infoText("Voice: transcript would change a paste marker. The draft is unchanged."),
                            error.InvalidTranscript => try ui.tr.infoText(notice(.decode)),
                            else => return err,
                        };
                        return true;
                    },
                }
            }
            if (ui.voice.?.phase == .listening and now >= self.until) {
                try self.finish(ui, now);
                return true;
            }
            ui.voice.?.seconds_left = @intCast(@divTrunc(self.until - now + 999, 1000));
            return !std.meta.eql(before, ui.voice.?);
        }
    };
}

const Fake = struct {
    next: ?wire.Event = null,
    stops: usize = 0,
    freed: ?*usize = null,

    fn start(_: Allocator) error{ OutOfMemory, VoicePackMissing }!Fake {
        return .{};
    }

    fn poll(self: *Fake) error{VoiceTransport}!?wire.Event {
        const ev = self.next;
        self.next = null;
        return ev;
    }

    fn stop(self: *Fake) error{VoiceTransport}!void {
        self.stops += 1;
    }

    fn deinit(self: *Fake) void {
        if (self.freed) |count| count.* += 1;
    }
};

test "VOICE-FLOW queued Enter and split escape sequences stay with the recording" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "a\r", "a\x1b", "a\x1b[2" }) |batch| {
        var ui = try Ui.init(a, 72, 20, "m", "p");
        defer ui.deinit();
        var session: Dictation(Fake) = .{};
        defer session.close(&ui);
        try ui.ed.setText("keep");
        try session.start(a, &ui, .shortcut, true, false, 10);
        session.phase(&ui, .decoding, 500);
        session.child.?.next = .{ .text = "result" };
        var reader: Reader = .{ .fd = undefined };
        defer reader.deinit();
        @memcpy(reader.buf[0..batch.len], batch);
        reader.len = batch.len;
        try session.key(&ui, reader.next().key, 550);
        _ = try session.tickInput(&ui, 550, &reader);
        try std.testing.expect(session.active());
        try std.testing.expectEqualStrings("keep", ui.editorText());
        if (batch.len == 4) {
            @memcpy(reader.buf[4..6], "0~");
            reader.len = 6;
        } else if (batch[1] == 0x1b) {
            reader.esc_since_ns = 0;
        }
        const key = reader.next().key;
        try session.key(&ui, key, 650);
        _ = try session.tickInput(&ui, 650, &reader);
        try std.testing.expect(!session.active());
        try std.testing.expectEqualStrings(if (key == .esc) "keep" else "keep result", ui.editorText());
        try std.testing.expectEqual(0, ui.ed.hist.items.len);
    }
}

test "VOICE-FLOW wait for audio, finish once, consume Enter while decoding, insert without sending" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 72, 20, "m", "p");
    defer ui.deinit();
    var session: Dictation(Fake) = .{};
    defer session.close(&ui);
    var closed: usize = 0;
    try ui.ed.setText("Please");
    try session.start(a, &ui, .shortcut, true, false, 100);
    session.child.?.freed = &closed;
    try std.testing.expect(ui.voice.?.phase == .opening);
    session.child.?.next = .ready;
    try std.testing.expect(try session.tick(&ui, 550));
    try std.testing.expect(ui.voice.?.phase == .listening);
    session.child.?.next = .{ .level = 60 };
    try std.testing.expect(try session.tick(&ui, 2550));
    try std.testing.expectEqual(28, ui.voice.?.seconds_left);
    try std.testing.expectEqual(60, ui.voice.?.levels[19]);
    try session.key(&ui, .enter, 2560);
    try session.key(&ui, .alt_m, 2590);
    try std.testing.expectEqual(1, session.child.?.stops);
    session.child.?.next = .decoding;
    try std.testing.expect(try session.tick(&ui, 2600));
    try session.key(&ui, .enter, 2610);
    try std.testing.expectEqualStrings("Please", ui.editorText());
    session.child.?.next = .{ .text = "check the tests" };
    try std.testing.expect(try session.tick(&ui, 2650));
    try std.testing.expectEqualStrings("Please check the tests", ui.editorText());
    try std.testing.expect(!session.active() and ui.voice == null);
    try std.testing.expectEqual(1, closed);
    try std.testing.expectEqual(0, ui.ed.hist.items.len);
}

test "VOICE-FLOW no activity on policy denial, busy turn, sensitive editor or command arguments" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 72, 20, "m", "p");
    defer ui.deinit();
    var session: Dictation(Fake) = .{};
    defer session.close(&ui);
    for ([_]Trigger{ .command, .shortcut }) |trigger| {
        const input = if (trigger == .command) "/voice record" else "draft";
        try ui.ed.setText(input);
        try session.start(a, &ui, trigger, false, false, 0);
        try std.testing.expect(!session.active());
        try session.start(a, &ui, trigger, true, true, 0);
        try std.testing.expect(!session.active());
        try std.testing.expectEqualStrings(input, ui.editorText());
    }
    for ([_][]const u8{ "/login test", "  !echo hello", "/voice more", "!!echo hello" }) |line| {
        try ui.ed.setText(line);
        try session.start(a, &ui, .shortcut, true, false, 0);
        try session.start(a, &ui, .command, true, false, 0);
        try std.testing.expect(!session.active());
        try std.testing.expectEqualStrings(line, ui.editorText());
    }
}

test "VOICE-FLOW every phase cancels immediately and late transcription is discarded" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 72, 20, "m", "p");
    defer ui.deinit();
    var session: Dictation(Fake) = .{};
    defer session.close(&ui);
    try ui.ed.setText("keep me");
    for ([_]Phase{ .opening, .listening, .stopping, .decoding, .slow }) |stage| {
        for ([_]Key{ .esc, .ctrl_c, .ctrl_d }) |k| {
            try session.start(a, &ui, .shortcut, true, false, 0);
            session.phase(&ui, stage, 0);
            try session.key(&ui, k, 50);
            try std.testing.expect(!session.active() and ui.voice == null);
        }
        try session.start(a, &ui, .shortcut, true, false, 0);
        session.phase(&ui, stage, 300);
        if (stage == .decoding) session.child.?.next = .{ .text = "too late" };
        try std.testing.expect(try session.tick(&ui, session.until));
        if (stage == .listening) {
            try std.testing.expectEqual(1, session.child.?.stops);
            try std.testing.expect(ui.voice.?.phase == .stopping);
            try std.testing.expect(try session.tick(&ui, session.until));
        }
        try std.testing.expect(!session.active() and ui.voice == null);
        try std.testing.expectEqualStrings("keep me", ui.editorText());
    }
}

test "VOICE-FLOW a scalar CPU gets a longer bounded deadline without extending capture" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 72, 20, "m", "p");
    defer ui.deinit();
    var session: Dictation(Fake) = .{};
    defer session.close(&ui);
    try session.start(a, &ui, .shortcut, true, false, 0);
    session.child.?.next = .ready;
    try std.testing.expect(try session.tick(&ui, 100));
    try std.testing.expectEqual(30, ui.voice.?.seconds_left);
    session.child.?.next = .decoding_slow;
    try std.testing.expect(try session.tick(&ui, 30100));
    try std.testing.expect(ui.voice.?.phase == .slow);
    try std.testing.expectEqual(240, ui.voice.?.seconds_left);
    try std.testing.expect(try session.tick(&ui, 150100));
    try std.testing.expectEqual(120, ui.voice.?.seconds_left);
    try std.testing.expect(try session.tick(&ui, 270100));
    try std.testing.expect(!session.active());
}

test "VOICE-FLOW local command, empty audio and speech resembling executable input" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 72, 20, "m", "p");
    defer ui.deinit();
    var session: Dictation(Fake) = .{};
    defer session.close(&ui);
    for ([_]wire.Event{ .{ .failure = .silent }, .{ .text = "/quit" }, .{ .text = "!pwd" } }) |ev| {
        try ui.ed.setText("/voice record ");
        try session.start(a, &ui, .command, true, false, 0);
        try std.testing.expect(session.active());
        session.phase(&ui, .decoding, 1);
        session.child.?.next = ev;
        try std.testing.expect(try session.tick(&ui, 2));
        try std.testing.expect(!session.active());
        try std.testing.expectEqualStrings("", ui.editorText());
    }
}

test "VOICE-KEY recording and hints follow the active shortcut through a cancelled session and Off" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 70, 17, "m", "p");
    defer ui.deinit();
    var bindings: Bindings = .{ .voice = .alt_i };
    var session: Dictation(Fake) = .{ .bindings = &bindings };
    defer session.close(&ui);
    try session.start(a, &ui, .shortcut, true, false, 0);
    try session.key(&ui, .esc, 5);
    try std.testing.expect(!session.active());
    try session.start(a, &ui, .shortcut, true, false, 10);
    session.child.?.next = .ready;
    _ = try session.tick(&ui, 30);
    try std.testing.expectEqualStrings("Alt+I", ui.voice.?.shortcut.?);
    try session.key(&ui, .alt_m, 40);
    try session.key(&ui, .f9, 45);
    try std.testing.expectEqual(0, session.child.?.stops);
    try session.key(&ui, .alt_i, 50);
    try std.testing.expectEqual(1, session.child.?.stops);
    try session.key(&ui, .esc, 60);
    bindings.voice = .off;
    try ui.ed.setText("/voice record");
    try session.start(a, &ui, .command, true, false, 70);
    session.child.?.next = .ready;
    _ = try session.tick(&ui, 90);
    try std.testing.expect(ui.voice.?.shortcut == null);
    try session.key(&ui, .alt_i, 100);
    try std.testing.expectEqual(0, session.child.?.stops);
    try session.key(&ui, .enter, 110);
    try std.testing.expectEqual(1, session.child.?.stops);
}
