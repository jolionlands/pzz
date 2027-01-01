//! Tells the person in another window that pz is done, or needs an answer.
//!
//! The loop of the TUI owns one `Notifier`. Print, json and rpc runs, and with
//! them every agent pz starts, have no such loop and say nothing.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const envz = @import("../env.zig");
const Focus = @import("../modes/tui/input.zig").Focus;

/// The setting `notify` (`docs/settings.md`).
pub const Mode = enum {
    /// The notification of the terminal, and nothing where it has none.
    auto,
    /// The terminal's bell, everywhere.
    bell,
    off,

    /// A name, not the number std.json would take for it as well.
    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Mode {
        const name = try std.json.innerParse([]const u8, alloc, source, options);
        return std.meta.stringToEnum(Mode, name) orelse error.InvalidEnumTag;
    }

    pub fn jsonParseFromValue(alloc: std.mem.Allocator, value: std.json.Value, options: std.json.ParseOptions) !Mode {
        const name = try std.json.innerParseFromValue([]const u8, alloc, value, options);
        return std.meta.stringToEnum(Mode, name) orelse error.InvalidEnumTag;
    }
};

pub const default_after_ms: u32 = 10 * std.time.ms_per_s;

const Word = enum {
    done,
    needs_you,

    fn text(self: Word) []const u8 {
        return switch (self) {
            .done => "done",
            .needs_you => "needs you",
        };
    }
};

/// The sequence a terminal shows as a notification.
const Form = enum { none, osc777, osc9, osc99 };

pub const Terminal = struct {
    form: Form = .none,
    /// tmux passes a sequence on only in a wrapper.
    tmux: bool = false,

    const by_term = std.StaticStringMap(Form).initComptime(.{
        .{ "xterm-kitty", .osc99 },
        .{ "xterm-ghostty", .osc777 },
        .{ "foot", .osc777 },
        .{ "foot-extra", .osc777 },
        .{ "rxvt-unicode", .osc777 },
        .{ "rxvt-unicode-256color", .osc777 },
    });
    const by_program = std.StaticStringMap(Form).initComptime(.{
        .{ "WezTerm", .osc777 },
        .{ "ghostty", .osc777 },
        .{ "Windows_Terminal", .osc777 },
        .{ "iTerm.app", .osc9 },
    });
    /// Variables that are still there inside tmux, which names itself in
    /// `TERM` and `TERM_PROGRAM`.
    const by_mark = [_]struct { name: []const u8, form: Form }{
        .{ .name = "KITTY_WINDOW_ID", .form = .osc99 },
        .{ .name = "GHOSTTY_RESOURCES_DIR", .form = .osc777 },
        .{ .name = "WEZTERM_PANE", .form = .osc777 },
        // Windows Terminal shows OSC 777 from 1.26 on and ignores it before.
        // It cannot be asked for its version. Its OSC 9 is a progress bar.
        .{ .name = "WT_SESSION", .form = .osc777 },
    };

    /// The terminal closest to pz decides: a terminal started from another one
    /// inherits the variables of the first.
    pub fn detect(get: *const fn ([]const u8) ?[]const u8) Terminal {
        const tmux = get("TMUX") != null;
        if (get("TERM")) |term| if (by_term.get(term)) |form| return .{ .form = form, .tmux = tmux };
        if (get("TERM_PROGRAM")) |program| if (!std.mem.eql(u8, program, "tmux"))
            return .{ .form = by_program.get(program) orelse .none, .tmux = tmux };
        if (get("LC_TERMINAL")) |name| if (std.mem.eql(u8, name, "iTerm2")) return .{ .form = .osc9, .tmux = tmux };
        for (by_mark) |mark| if (get(mark.name) != null) return .{ .form = mark.form, .tmux = tmux };
        return .{ .tmux = tmux };
    }

    /// `title` comes from `label`: nothing in it can end the sequence.
    fn write(self: Terminal, out: *std.Io.Writer, title: []const u8, word: []const u8) !void {
        if (self.form == .none) return;
        // Inside the wrapper every ESC is sent twice.
        const esc = if (self.tmux) "\x1b\x1b" else "\x1b";
        if (self.tmux) try out.writeAll("\x1bPtmux;");
        switch (self.form) {
            .none => unreachable,
            .osc777 => try out.print("{s}]777;notify;{s};{s}{s}\\", .{ esc, title, word, esc }),
            .osc9 => try out.print("{s}]9;{s}: {s}{s}\\", .{ esc, title, word, esc }),
            .osc99 => try out.print("{s}]99;;{s}: {s}{s}\\", .{ esc, title, word, esc }),
        }
        if (self.tmux) try out.writeAll("\x1b\\");
    }
};

const max_title = 120;

/// The session's title as one short line. Control characters, the 8-bit ones
/// too, become a space, and `;` a comma: a title can neither end the sequence
/// it is written in nor add a field to it.
fn label(buf: *[max_title]u8, raw: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        const char = raw[i..@min(raw.len, i + len)];
        const good = std.unicode.utf8ValidateSlice(char);
        const piece = if (!good) " " else switch (std.unicode.utf8Decode(char) catch unreachable) {
            0...0x20, 0x7f...0x9f => " ",
            ';' => ",",
            else => char,
        };
        i += if (good) len else 1;
        if (piece[0] == ' ' and (n == 0 or buf[n - 1] == ' ')) continue;
        if (n + piece.len > buf.len) break;
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

/// What pz does on this pass of its loop.
pub const Work = struct {
    busy: bool,
    /// The person stops it.
    stopped: bool = false,
    /// It ended with something only the person can answer.
    waits: bool = false,
};

pub const Notifier = struct {
    mode: Mode,
    after_ms: u32 = default_after_ms,
    terminal: Terminal = .{},
    /// From the user's own settings, never from a project (`config.zig`).
    command: []const []const u8 = &.{},
    /// Where the command starts. Not in the project: Windows looks for a
    /// program in the working directory first.
    home: ?[]const u8 = null,
    out: *std.Io.Writer,
    focus: ?*Focus = null,

    on: bool = false,
    /// Since when pz works, without the time it waited for an answer.
    since: ?i64 = null,
    asked: i64 = 0,
    stopped: bool = false,
    said_failure: bool = false,

    /// Turns the focus reports on, unless there is nothing to tell with.
    pub fn start(self: *Notifier) !void {
        self.on = switch (self.mode) {
            .off => false,
            .bell => true,
            .auto => self.terminal.form != .none or self.command.len != 0,
        };
        if (!self.on) return;
        if (self.focus) |focus| focus.last = null;
        try self.out.writeAll(Focus.on);
        // Only a terminal pz knows: some print a query they do not understand.
        // tmux says at once whether it has the focus.
        if (self.terminal.form != .none and !self.terminal.tmux) try self.out.writeAll(Focus.query);
        try self.out.flush();
    }

    pub fn stop(self: *Notifier) !void {
        if (!self.on) return;
        self.on = false;
        try self.out.writeAll(Focus.off);
        try self.out.flush();
    }

    /// Called on every pass of the loop, after everything that starts a turn
    /// by itself. Turns that follow each other are one piece of work.
    pub fn poll(self: *Notifier, work: Work, title: []const u8, now: i64) !void {
        if (work.busy) {
            if (self.since == null) self.since = now;
            self.stopped = work.stopped;
            return;
        }
        const since = self.since orelse return;
        self.since = null;
        if (self.stopped) return;
        if (work.waits) return self.tell(.needs_you, title);
        if (now -| since >= self.after_ms) try self.tell(.done, title);
    }

    /// A question or an approval is on the screen.
    pub fn asks(self: *Notifier, title: []const u8, now: i64) !void {
        self.asked = now;
        try self.tell(.needs_you, title);
    }

    pub fn answered(self: *Notifier, now: i64) void {
        if (self.since) |*since| since.* += now -| self.asked;
    }

    fn tell(self: *Notifier, word: Word, title: []const u8) !void {
        if (!self.on) return;
        if (self.focus) |focus| if (focus.held()) return;
        var buf: [max_title]u8 = undefined;
        const name = label(&buf, title);
        const shown = if (name.len == 0) "pz" else name;
        if (self.mode == .bell) try self.out.writeAll("\x07") else try self.terminal.write(self.out, shown, word.text());
        try self.out.flush();
        if (self.command.len != 0) run(self.command, self.home, shown, word.text());
    }

    /// True once, after a command that could not start.
    pub fn commandFailed(self: *Notifier) bool {
        if (self.said_failure or !start_failed.load(.acquire)) return false;
        self.said_failure = true;
        return true;
    }
};

/// The threads below can outlive the notifier.
var start_failed: std.atomic.Value(bool) = .init(false);

/// Starts the command on a thread of its own, which then waits for it: the
/// loop does not wait, and no dead process stays behind.
fn run(command: []const []const u8, home: ?[]const u8, title: []const u8, word: []const u8) void {
    const job = Job.create(command, home, title, word) catch return start_failed.store(true, .release);
    const thread = std.Thread.spawn(.{}, Job.work, .{job}) catch {
        job.destroy();
        return start_failed.store(true, .release);
    };
    thread.detach();
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8,
    home: ?[]const u8,

    fn create(command: []const []const u8, home: ?[]const u8, title: []const u8, word: []const u8) !*Job {
        const job = try std.heap.smp_allocator.create(Job);
        errdefer std.heap.smp_allocator.destroy(job);
        job.arena = .init(std.heap.smp_allocator);
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        const argv = try a.alloc([]const u8, command.len + 2);
        for (command, argv[0..command.len]) |arg, *slot| slot.* = try a.dupe(u8, arg);
        argv[command.len] = try a.dupe(u8, title);
        argv[command.len + 1] = try a.dupe(u8, word);
        job.argv = argv;
        job.home = if (home) |dir| try a.dupe(u8, dir) else null;
        return job;
    }

    fn destroy(job: *Job) void {
        job.arena.deinit();
        std.heap.smp_allocator.destroy(job);
    }

    fn work(job: *Job) void {
        defer job.destroy();
        var child = std.process.spawn(iog.get(), .{
            .argv = job.argv,
            .cwd = if (job.home) |dir| .{ .path = dir } else .inherit,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
            // Its own group: closing the terminal does not end it.
            .pgid = if (builtin.os.tag == .windows) null else 0,
        }) catch return start_failed.store(true, .release);
        _ = child.wait(iog.get()) catch {}; // its result is of no interest
    }
};

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// The terminal a fake environment describes: `NAME=value` words.
fn detectIn(comptime vars: []const u8) Terminal {
    return Terminal.detect(&struct {
        fn get(key: []const u8) ?[]const u8 {
            var words = std.mem.tokenizeScalar(u8, vars, ' ');
            while (words.next()) |word| {
                if (word.len > key.len and word[key.len] == '=' and std.mem.startsWith(u8, word, key)) return word[key.len + 1 ..];
            }
            return null;
        }
    }.get);
}

test "TURN-NOTIFY every terminal gets the bytes it shows as a notification" {
    const Case = struct { terminal: Terminal, bytes: []const u8 };
    const osc777 = "\x1b]777;notify;Desk;done\x1b\\";
    const osc9 = "\x1b]9;Desk: done\x1b\\";
    const osc99 = "\x1b]99;;Desk: done\x1b\\";
    for ([_]Case{
        .{ .terminal = detectIn("WT_SESSION=1 TERM=xterm-256color"), .bytes = osc777 },
        .{ .terminal = detectIn("WT_SESSION=1"), .bytes = osc777 },
        .{ .terminal = detectIn("TERM=xterm-256color TERM_PROGRAM=WezTerm"), .bytes = osc777 },
        .{ .terminal = detectIn("TERM=xterm-ghostty"), .bytes = osc777 },
        .{ .terminal = detectIn("TERM=xterm-256color TERM_PROGRAM=ghostty"), .bytes = osc777 },
        .{ .terminal = detectIn("TERM=foot"), .bytes = osc777 },
        .{ .terminal = detectIn("TERM=rxvt-unicode-256color"), .bytes = osc777 },
        .{ .terminal = detectIn("TERM_PROGRAM=iTerm.app"), .bytes = osc9 },
        // iTerm2 over ssh.
        .{ .terminal = detectIn("TERM=xterm-256color LC_TERMINAL=iTerm2"), .bytes = osc9 },
        .{ .terminal = detectIn("TERM=xterm-kitty"), .bytes = osc99 },
        // Inside tmux, which hides the terminal's own names.
        .{ .terminal = detectIn("TMUX=/tmp/t TERM=tmux-256color TERM_PROGRAM=tmux WT_SESSION=1"), .bytes = "\x1bPtmux;\x1b\x1b]777;notify;Desk;done\x1b\x1b\\\x1b\\" },
        .{ .terminal = detectIn("TMUX=/tmp/t TERM=tmux-256color TERM_PROGRAM=tmux KITTY_WINDOW_ID=1"), .bytes = "\x1bPtmux;\x1b\x1b]99;;Desk: done\x1b\x1b\\\x1b\\" },
        // A terminal pz does not know, also one started from a known one.
        .{ .terminal = detectIn("TERM=xterm-256color"), .bytes = "" },
        .{ .terminal = detectIn("TERM=xterm-256color TERM_PROGRAM=Apple_Terminal"), .bytes = "" },
        .{ .terminal = detectIn("TERM=xterm-256color TERM_PROGRAM=vscode WT_SESSION=1"), .bytes = "" },
        .{ .terminal = detectIn("TMUX=/tmp/t TERM=tmux-256color TERM_PROGRAM=tmux"), .bytes = "" },
        .{ .terminal = detectIn(""), .bytes = "" },
    }) |case| {
        var buf: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        try case.terminal.write(&out, "Desk", "done");
        try testing.expectEqualStrings(case.bytes, out.buffered());
    }
}

test "TURN-NOTIFY a title cannot end the sequence, change it or run on" {
    const long: [200]u8 = @splat('x');
    for ([_][2][]const u8{
        .{ "Desk", "Desk" },
        .{ "", "" },
        .{ " \t\r\n", "" },
        .{ "a\x07b", "a b" },
        .{ "a\x1b\\b", "a \\b" },
        .{ "a\x1b]777;notify;x;y\x07b", "a ]777,notify,x,y b" },
        // The 8-bit forms: ST, OSC and a CSI, as characters and as bare bytes.
        .{ "a\u{9c}b\u{9d}c\u{9b}d\x7fe", "a b c d e" },
        .{ "a\x9cb\x9dc\xa0d", "a b c d" },
        .{ "4;1;50", "4,1,50" },
        .{ "caf\u{e9} \u{1f642}", "caf\u{e9} \u{1f642}" },
        // Broken UTF-8, at the end too.
        .{ "a\xe2\x82", "a" },
        .{ "a\xe2\x28\xa1b", "a ( b" },
        .{ &long, long[0..max_title] },
        // 119 bytes and a character of two: it does not fit and is left out whole.
        .{ long[0 .. max_title - 1] ++ "\u{e9}", long[0 .. max_title - 1] },
        .{ long[0 .. max_title - 2] ++ "\u{e9}z", long[0 .. max_title - 2] ++ "\u{e9}" },
    }) |case| {
        var buf: [max_title]u8 = undefined;
        try testing.expectEqualStrings(case[1], label(&buf, case[0]));
    }
}

test "TURN-NOTIFY property: any title gives one short line without a control character" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { raw: zc.String }) bool {
            var buf: [max_title]u8 = undefined;
            const safe = label(&buf, args.raw.slice());
            var chars = (std.unicode.Utf8View.init(safe) catch return false).iterator();
            while (chars.nextCodepoint()) |cp| switch (cp) {
                0...0x1f, 0x7f...0x9f, ';' => return false,
                else => {},
            };
            return true;
        }
    }.prop, .{ .iterations = 500 });
}

/// A notifier in Windows Terminal that writes into memory.
const Probe = struct {
    out: std.Io.Writer.Allocating = .init(testing.allocator),
    focus: Focus = .{},
    notifier: Notifier = undefined,

    fn start(self: *Probe, mode: Mode) !*Notifier {
        self.notifier = .{ .mode = mode, .terminal = .{ .form = .osc777 }, .out = &self.out.writer, .focus = &self.focus };
        try self.notifier.start();
        self.out.clearRetainingCapacity();
        return &self.notifier;
    }

    /// One piece of work from `from` to `to`.
    fn work(self: *Probe, from: i64, to: i64) !void {
        try self.notifier.poll(.{ .busy = true }, "Desk", from);
        try self.notifier.poll(.{ .busy = false }, "Desk", to);
    }

    fn expect(self: *Probe, want: []const u8) !void {
        try testing.expectEqualStrings(want, self.out.written());
        self.out.clearRetainingCapacity();
    }
};

const said_done = "\x1b]777;notify;Desk;done\x1b\\";
const said_needs_you = "\x1b]777;notify;Desk;needs you\x1b\\";

test "TURN-NOTIFY one message for one end, and none for a short turn" {
    var probe: Probe = .{};
    defer probe.out.deinit();
    const n = try probe.start(.auto);
    // Nothing ran yet.
    try n.poll(.{ .busy = false }, "Desk", 0);
    try probe.expect("");
    try probe.work(1_000, 10_999);
    try probe.expect("");
    try probe.work(20_000, 30_000);
    try probe.expect(said_done);
    // The loop goes on for hours: nothing changed.
    try n.poll(.{ .busy = false }, "Desk", 31_000);
    try n.poll(.{ .busy = false }, "Desk", 9_000_000);
    try probe.expect("");
    // Two queued messages: pz never came to rest between them.
    try n.poll(.{ .busy = true }, "Desk", 40_000);
    try n.poll(.{ .busy = true }, "Desk", 48_000);
    try probe.work(56_000, 57_000);
    try probe.expect(said_done);
    // The limit is a setting.
    n.after_ms = 0;
    try probe.work(60_000, 60_000);
    try probe.expect(said_done);
    // No title: the name of the program.
    try n.poll(.{ .busy = true }, "", 70_000);
    try n.poll(.{ .busy = false }, "", 90_000);
    try probe.expect("\x1b]777;notify;pz;done\x1b\\");
}

test "TURN-NOTIFY a question is told at once, and its wait is not the turn's time" {
    var probe: Probe = .{};
    defer probe.out.deinit();
    const n = try probe.start(.auto);
    try n.poll(.{ .busy = true }, "Desk", 0);
    try n.asks("Desk", 2_000);
    try probe.expect(said_needs_you);
    n.answered(602_000);
    // Four seconds of work around ten minutes of waiting.
    try n.poll(.{ .busy = false }, "Desk", 604_000);
    try probe.expect("");
    // Each question is one of its own, and the end of a long turn is told too.
    try n.poll(.{ .busy = true }, "Desk", 700_000);
    try n.asks("Desk", 701_000);
    n.answered(702_000);
    try n.asks("Desk", 703_000);
    n.answered(704_000);
    try n.poll(.{ .busy = false }, "Desk", 720_000);
    try probe.expect(said_needs_you ++ said_needs_you ++ said_done);
    // A turn that ends with a question, such as a finished plan: one message.
    try n.poll(.{ .busy = true }, "Desk", 800_000);
    try n.poll(.{ .busy = false, .waits = true }, "Desk", 801_000);
    try probe.expect(said_needs_you);
}

test "TURN-NOTIFY nothing for the one who stopped it" {
    var probe: Probe = .{};
    defer probe.out.deinit();
    const n = try probe.start(.auto);
    try n.poll(.{ .busy = true }, "Desk", 0);
    try n.poll(.{ .busy = true, .stopped = true }, "Desk", 20_000);
    try n.poll(.{ .busy = false, .stopped = true }, "Desk", 20_100);
    try probe.expect("");
    // The queued message that follows a stopped turn ends by itself.
    try n.poll(.{ .busy = true, .stopped = true }, "Desk", 30_000);
    try probe.work(30_100, 50_000);
    try probe.expect(said_done);
}

test "TURN-NOTIFY nothing while the terminal is in front, if it says so" {
    var probe: Probe = .{};
    defer probe.out.deinit();
    const n = try probe.start(.auto);
    probe.focus.last = true;
    try probe.work(0, 20_000);
    try n.asks("Desk", 30_000);
    try probe.expect("");
    probe.focus.last = false;
    // What went unsaid stays unsaid.
    try n.poll(.{ .busy = false }, "Desk", 40_000);
    try probe.expect("");
    try probe.work(50_000, 70_000);
    try probe.expect(said_done);
    // A terminal that never says a word, whatever is typed in it.
    probe.focus = .{ .typed = true };
    try probe.work(80_000, 100_000);
    try probe.expect(said_done);
}

test "TURN-NOTIFY the setting decides, and a terminal is only touched for a reason" {
    const query = Focus.on ++ Focus.query;
    const Case = struct { mode: Mode, terminal: Terminal = .{}, command: []const []const u8 = &.{}, start: []const u8, done: []const u8 };
    for ([_]Case{
        .{ .mode = .off, .terminal = .{ .form = .osc777 }, .command = &.{"never"}, .start = "", .done = "" },
        .{ .mode = .auto, .terminal = .{ .form = .osc777 }, .start = query, .done = said_done },
        .{ .mode = .auto, .terminal = .{ .form = .osc9, .tmux = true }, .start = Focus.on, .done = "\x1bPtmux;\x1b\x1b]9;Desk: done\x1b\x1b\\\x1b\\" },
        // No notification to show, and no bell nobody asked for.
        .{ .mode = .auto, .start = "", .done = "" },
        .{ .mode = .bell, .start = Focus.on, .done = "\x07" },
        .{ .mode = .bell, .terminal = .{ .form = .osc777 }, .start = query, .done = "\x07" },
        .{ .mode = .bell, .terminal = .{ .form = .osc777, .tmux = true }, .start = Focus.on, .done = "\x07" },
    }) |case| {
        var probe: Probe = .{};
        defer probe.out.deinit();
        probe.notifier = .{ .mode = case.mode, .terminal = case.terminal, .command = case.command, .out = &probe.out.writer };
        try probe.notifier.start();
        try probe.expect(case.start);
        try probe.work(0, 20_000);
        try probe.expect(case.done);
        try probe.notifier.stop();
        try probe.expect(if (case.start.len == 0) "" else Focus.off);
        // Stopped, as while an external editor has the terminal.
        try probe.work(30_000, 50_000);
        try probe.expect("");
    }
}

test "TURN-NOTIFY a command that cannot start is said once" {
    start_failed.store(false, .release);
    defer start_failed.store(false, .release);
    var probe: Probe = .{};
    defer probe.out.deinit();
    probe.notifier = .{ .mode = .auto, .command = &.{"pz-no-such-program"}, .out = &probe.out.writer };
    const n = &probe.notifier;
    try n.start();
    probe.out.clearRetainingCapacity();
    try testing.expect(!n.commandFailed());
    try probe.work(0, 20_000);
    // This terminal shows nothing itself.
    try probe.expect("");
    const deadline = iog.unixMilli() + 20_000;
    while (!n.commandFailed()) {
        if (iog.unixMilli() > deadline) return error.TestUnexpectedResult;
        try iog.sleepNs(5 * std.time.ns_per_ms);
    }
    try testing.expect(!n.commandFailed());
}

test "TURN-NOTIFY the command gets two words, starts outside the project and leaves no process behind" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    const home = try iog.realpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    // It writes its own number, so that the test can see it end and be gone.
    const script = "printf '%s|%s|%s|%s|%s' \"$#\" \"$1\" \"$2\" \"$PWD\" \"$$\" > part; mv part said; exec sleep \"$0\"";
    for ([_][]const u8{ "0", "30" }) |seconds| {
        const began = iog.unixMilli();
        run(&.{ "/bin/sh", "-c", script, seconds }, home, "De$HOME `x`", "needs you");
        // The caller goes on at once, also with a command that takes its time.
        try testing.expect(iog.unixMilli() - began < 5_000);
        const said = while (true) {
            if (tmp.dir.readFileAlloc(iog.get(), "home/said", a, .limited(4096))) |text| break text else |_| {}
            if (iog.unixMilli() - began > 20_000) return error.TestUnexpectedResult;
            try iog.sleepNs(5 * std.time.ns_per_ms);
        };
        defer a.free(said);
        try tmp.dir.deleteFile(iog.get(), "home/said");
        const at = std.mem.lastIndexOfScalar(u8, said, '|').?;
        const want = try std.fmt.allocPrint(a, "2|De$HOME `x`|needs you|{s}", .{home});
        defer a.free(want);
        try testing.expectEqualStrings(want, said[0..at]);
        const pid = try std.fmt.parseInt(std.posix.pid_t, said[at + 1 ..], 10);
        if (!std.mem.eql(u8, seconds, "0")) try std.posix.kill(pid, .KILL);
        // A dead child nobody waited for keeps its entry.
        const entry = try std.fmt.allocPrint(a, "/proc/{d}", .{pid});
        defer a.free(entry);
        while (true) {
            iog.cwd().access(iog.get(), entry, .{}) catch break;
            if (iog.unixMilli() - began > 20_000) return error.LeftAZombie;
            try iog.sleepNs(5 * std.time.ns_per_ms);
        }
    }
}
