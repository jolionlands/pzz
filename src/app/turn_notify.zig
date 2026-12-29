//! Tell the terminal when a turn is done, or when a question or an approval
//! waits for the person (PZZ-14).
//!
//! One change of state says one thing:
//!
//! 1. one sequence, by the terminal pz runs in. Only two of them carry text:
//!    `OSC 9;4;<state>;<title>` of Windows Terminal, whose `<state>` is `0`
//!    when the turn is done and `2` when a question waits, and `OSC
//!    777;notify;<title>;<body>` of kitty, wezterm, konsole and foot. Every
//!    other terminal gets the bell, which carries no text: the words of the
//!    change travel by the settings command, never by a sequence the terminal
//!    would show as a line.
//! 2. an optional command from the settings, spawned without a shell, with the
//!    session's title and the word as its last two arguments, killed after
//!    `spawn_grace_ms` so it cannot hold the session up.
//!
//! Nothing is written while the terminal holds the focus and reports it to us
//! (`CSI ? 1004 h` enabled, so `CSI I` / `CSI O` arrive), and nothing is
//! written for a turn that finished inside `threshold_ms`. A question or an
//! approval waits whatever the clock says.
//!
//! The text is the session's title and `done` or `needs you`. The conversation
//! is never part of it, and every byte written into a sequence is stripped of
//! the control characters that could end it early.
const std = @import("std");
const iog = @import("iog");
const env = @import("../env.zig");

/// How long a turn has to run before pz says the turn is done. Zero says it
/// always; the settings default is 10000.
pub const default_threshold_ms: u64 = 10_000;

/// The two words pz says, and nothing else.
pub const words = struct {
    pub const done: []const u8 = "done";
    pub const needs_you: []const u8 = "needs you";
};

/// The terminal pz runs in.
pub const Kind = enum {
    /// Windows Terminal: `OSC 9`, BEL terminated. It carries no text of its
    /// own, so the title is written into the same sequence after the state.
    windows_terminal,
    /// kitty, wezterm, konsole, foot: `OSC 777;notify;<title>;<body>`, ST
    /// terminated.
    kitty,
    /// Every other terminal: the bell.
    bell,

    pub const seq = struct {
        /// Windows Terminal's progress sequence. It carries a state, not text:
        /// `;0;` is done, `;2;` is a wait. The title is what follows it.
        pub const windows_terminal_done: []const u8 = "\x1b]9;4;0;";
        pub const windows_terminal_needs: []const u8 = "\x1b]9;4;2;";
        pub const kitty: []const u8 = "\x1b]777;notify;{s};{s}\x1b\\";
        pub const bell: []const u8 = "\x07";
        pub const bel: u8 = 0x07;
    };

    /// The bytes of one change: the sequence of this terminal, with the title
    /// and the word filled in. Control characters are stripped, so no byte
    /// from a session can end a sequence early.
    pub fn format(
        self: Kind,
        alloc: std.mem.Allocator,
        title: []const u8,
        word: []const u8,
    ) ![]u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(alloc);
        switch (self) {
            .windows_terminal => {
                try out.appendSlice(alloc, switch (word) {
                    words.done => seq.windows_terminal_done,
                    else => seq.windows_terminal_needs,
                });
                const safe = try label(alloc, title);
                defer alloc.free(safe);
                try out.appendSlice(alloc, safe);
                try out.append(alloc, seq.bel);
            },
            .kitty => {
                const safe_title = try label(alloc, title);
                defer alloc.free(safe_title);
                const safe_word = try label(alloc, word);
                defer alloc.free(safe_word);
                const body = try std.fmt.allocPrint(alloc, seq.kitty, .{ safe_title, safe_word });
                defer alloc.free(body);
                try out.appendSlice(alloc, body);
            },
            .bell => try out.appendSlice(alloc, seq.bell),
        }
        return out.toOwnedSlice(alloc);
    }
};

fn lookupEnv(key: []const u8) ?[]const u8 {
    return env.lookup(key);
}

/// The terminal of this process, from the variables the terminals set.
/// Windows Terminal is read first: it is the only one of the three that takes
/// `OSC 9`, and it answers `WT_SESSION` and `TERM_PROGRAM` at once.
pub fn detect(get: *const fn ([]const u8) ?[]const u8) Kind {
    if (get("WT_SESSION") != null) return .windows_terminal;
    if (get("TERM_PROGRAM")) |program| {
        if (std.ascii.eqlIgnoreCase(program, "WezTerm")) return .kitty;
        if (std.ascii.eqlIgnoreCase(program, "konsole")) return .kitty;
    }
    if (get("KITTY_WINDOW_ID") != null) return .kitty;
    return .bell;
}

pub fn detectSelf() Kind {
    return detect(lookupEnv);
}

/// The text of one change: the session's title and the word. A session with
/// no title says the word alone.
pub fn text(alloc: std.mem.Allocator, title: []const u8, word: []const u8) ![]u8 {
    if (title.len == 0) return alloc.dupe(u8, word);
    return std.fmt.allocPrint(alloc, "{s} {s}", .{ title, word });
}

/// `text_` free of every control character: a title that carries a BEL, an ESC
/// or a newline cannot end the sequence it is written into, nor start a line
/// of its own in the command's arguments.
pub fn label(alloc: std.mem.Allocator, text_: []const u8) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text_.len) {
        const n = std.unicode.utf8ByteSequenceLength(text_[i]) catch {
            i += 1;
            continue;
        };
        if (i + n > text_.len) break;
        const cp = std.unicode.utf8Decode(text_[i .. i + n]) catch {
            i += 1;
            continue;
        };
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) {
            i += n;
            continue;
        }
        try out.appendSlice(alloc, text_[i .. i + n]);
        i += n;
    }
    return out.toOwnedSlice(alloc);
}

/// The arguments of the optional command: its own words, then the session's
/// title and the word, each free of control characters. The caller owns the
/// list and the items it holds.
pub fn argvOf(
    alloc: std.mem.Allocator,
    command: []const []const u8,
    title: []const u8,
    word: []const u8,
) ![][]const u8 {
    var out = std.ArrayListUnmanaged([]const u8).empty;
    errdefer out.deinit(alloc);
    for (command) |arg| try out.append(alloc, try label(alloc, arg));
    errdefer for (out.items) |arg| alloc.free(arg);
    try out.append(alloc, try label(alloc, title));
    try out.append(alloc, try label(alloc, word));
    return out.toOwnedSlice(alloc);
}

/// Where a notification goes. The run writes to its terminal and spawns the
/// command; a test writes into a buffer and records the arguments, so the
/// bytes and the argv are checked where they are made.
pub const Sink = struct {
    write: *const fn (*Sink, []const u8) anyerror!void = writeIo,
    run: *const fn (*Sink, []const []const u8) void = runIo,

    pub fn writeAll(self: *Sink, bytes: []const u8) !void {
        return self.write(self, bytes);
    }

    pub fn spawn(self: *Sink, argv: []const []const u8) void {
        return self.run(self, argv);
    }
};

fn writeIo(sink: *Sink, bytes: []const u8) anyerror!void {
    _ = sink;
    try iog.stdoutWrite(bytes);
}

fn runIo(sink: *Sink, argv: []const []const u8) void {
    spawnDetached(sink, argv, spawn_grace_ms);
}

/// How long a notification command is given before it is killed: it never
/// holds the session up past the change that started it.
pub const spawn_grace_ms: u64 = 250;

/// Spawn the command without a shell and wait for it at most `grace_ms`. A
/// command that never ends is killed and left to the OS.
pub fn spawnDetached(sink: *Sink, argv: []const []const u8, grace_ms: u64) void {
    _ = sink;
    if (argv.len == 0 or argv[0].len == 0) return;
    var child = std.process.spawn(iog.get(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return;
    const io = iog.get();
    const deadline = iog.unixMilli() +| @as(i64, @intCast(grace_ms));
    while (true) {
        const left = deadline - iog.unixMilli();
        if (left <= 0) {
            child.kill(io);
            _ = child.wait(io) catch {};
            return;
        }
        const poll_ms: i32 = @intCast(@min(left, 20));
        var fds = [_]std.posix.pollfd{.{ .fd = child.id.?, .events = 0, .revents = 0 }};
        const ready = std.posix.poll(&fds, poll_ms) catch 0;
        if (ready != 0) break;
    }
    _ = child.wait(io) catch {};
}

/// The state a change moves to. `needs_you` is a question or an approval;
/// `idle` is a turn that finished.
pub const State = enum { idle, needs_you };

/// What the notifier keeps, and the one decision it makes per change.
pub const Notifier = struct {
    alloc: std.mem.Allocator,
    kind: Kind = .bell,
    enabled: bool = false,
    threshold_ms: u64 = default_threshold_ms,
    command: ?[]const []const u8 = null,
    sink: Sink = .{},
    /// The state of the last change this notifier saw, or null before the
    /// first one. A notification is written only on a change.
    last: ?State = null,
    /// Whether the terminal reports its focus to us. False is unknown.
    focus_reports: bool = false,
    /// What the terminal reported about the focus.
    focused: bool = false,
    /// The last sequence written, owned by the notifier: a test reads it back.
    written: ?[]u8 = null,
    /// The last argv handed to the command, owned by the notifier.
    spawned: ?[][]const u8 = null,

    pub fn init(alloc: std.mem.Allocator) Notifier {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Notifier) void {
        if (self.written) |w| self.alloc.free(w);
        if (self.spawned) |args| {
            for (args) |arg| self.alloc.free(arg);
            self.alloc.free(args);
        }
        self.* = undefined;
    }

    pub fn setFocusReports(self: *Notifier, reports: bool) void {
        self.focus_reports = reports;
    }

    pub fn onFocus(self: *Notifier, focused: bool) void {
        self.focused = focused;
    }

    /// One change of state. Returns the bytes written, or null when the change
    /// is not reported: the setting is off, the terminal holds the focus and
    /// reports it, the state did not change, or the turn was shorter than the
    /// limit and nothing waits.
    pub fn note(self: *Notifier, state: State, title: []const u8, span_ms: u64) !?[]const u8 {
        if (self.written) |old| {
            self.alloc.free(old);
            self.written = null;
        }
        if (self.spawned) |old| {
            for (old) |arg| self.alloc.free(arg);
            self.alloc.free(old);
            self.spawned = null;
        }
        if (!self.enabled) return null;
        if (self.last != null and self.last.? == state) return null;
        self.last = state;
        if (state == .idle and span_ms < self.threshold_ms) return null;
        if (self.focus_reports and self.focused) return null;
        const word = switch (state) {
            .idle => words.done,
            .needs_you => words.needs_you,
        };
        const seq = try Kind.format(self.kind, self.alloc, title, word);
        defer self.alloc.free(seq);
        try self.sink.writeAll(seq);
        self.written = try self.alloc.dupe(u8, seq);
        if (self.command) |argv| {
            self.spawned = try argvOf(self.alloc, argv, title, word);
            self.sink.spawn(self.spawned.?);
        }
        return self.written;
    }
};

// ── tests ───────────────────────────────────────────────────────────────────

/// A sink that records what was written and what was spawned.
const Rec = struct {
    buf: std.ArrayListUnmanaged(u8) = .empty,
    calls: usize = 0,
    spawns: usize = 0,
    last_argv: [][]const u8 = &.{},

    fn write(rec: *Rec, sink: *Sink, data: []const u8) anyerror!void {
        _ = sink;
        try rec.buf.appendSlice(std.testing.allocator, data);
        rec.calls += 1;
    }

    fn run(rec: *Rec, sink: *Sink, argv: []const []const u8) void {
        _ = sink;
        rec.calls += 1;
        rec.spawns += 1;
        rec.last_argv = argv;
    }

    /// The sink of this recorder. The two functions take the recorder through
    /// the `self` pointer of the method, which is this one.
    fn sinkOf(rec: *Rec) Sink {
        return .{ .write = @ptrCast(&write), .run = @ptrCast(&run) };
    }
};

fn sinkOf(rec: *Rec) Sink {
    return Rec.sinkOf(rec);
}

test "PZZ-14: exactly one sequence per change, exact bytes per terminal kind" {
    const a = std.testing.allocator;
    // Windows Terminal: OSC 9, BEL terminated, the title inside it.
    var wt = Notifier.init(a);
    defer wt.deinit();
    wt.enabled = true;
    wt.kind = .windows_terminal;
    var wt_rec = Rec{};
    wt.sink = sinkOf(&wt_rec);
    const first = (try wt.note(.idle, "Desk", 12_000)).?;
    try std.testing.expectEqualStrings("\x1b]9;4;0;Desk\x07", first);
    // The same state again says nothing: one notification per change.
    try std.testing.expect((try wt.note(.idle, "Desk", 12_000)) == null);
    try std.testing.expectEqual(@as(usize, 1), wt_rec.calls);
    // The change back does.
    const back = (try wt.note(.working, "Desk", 0)).?;
    try std.testing.expectEqualStrings("\x1b]9;4;2;Desk\x07", back);
    try std.testing.expectEqual(@as(usize, 2), wt_rec.calls);

    // kitty: OSC 777 with the title and the word, ST terminated.
    var kitty = Notifier.init(a);
    defer kitty.deinit();
    kitty.enabled = true;
    kitty.kind = .kitty;
    var kitty_rec = Rec{};
    kitty.sink = sinkOf(&kitty_rec);
    const need = (try kitty.note(.needs_you, "Desk", 0)).?;
    try std.testing.expectEqualStrings("\x1b]777;notify;Desk;needs you\x1b\\", need);
    try std.testing.expectEqual(@as(usize, 1), kitty_rec.calls);

    // Every other terminal: the bell.
    var bell = Notifier.init(a);
    defer bell.deinit();
    bell.enabled = true;
    var bell_rec = Rec{};
    bell.sink = sinkOf(&bell_rec);
    const rung = (try bell.note(.idle, "Desk", 12_000)).?;
    try std.testing.expectEqualStrings("\x07", rung);
    try std.testing.expectEqual(@as(usize, 1), bell_rec.calls);
}

test "PZZ-14: nothing for a short turn, nothing with the setting off" {
    const a = std.testing.allocator;
    var off = Notifier.init(a);
    defer off.deinit();
    off.kind = .kitty;
    var off_rec = Rec{};
    off.sink = sinkOf(&off_rec);
    try std.testing.expect((try off.note(.idle, "Desk", 60_000)) == null);
    try std.testing.expect((try off.note(.needs_you, "Desk", 0)) == null);
    try std.testing.expectEqual(@as(usize, 0), off_rec.calls);

    var short = Notifier.init(a);
    defer short.deinit();
    short.enabled = true;
    short.kind = .kitty;
    var short_rec = Rec{};
    short.sink = sinkOf(&short_rec);
    // 9999 ms of a 10000 ms limit: nothing.
    try std.testing.expect((try short.note(.idle, "Desk", 9_999)) == null);
    // The limit itself says it.
    const said = (try short.note(.idle, "Desk", 10_000)).?;
    try std.testing.expectEqualStrings("\x1b]777;notify;Desk;done\x1b\\", said);
    // A question waits whatever the clock says.
    const asked = (try short.note(.needs_you, "Desk", 0)).?;
    try std.testing.expectEqualStrings("\x1b]777;notify;Desk;needs you\x1b\\", asked);
    try std.testing.expectEqual(@as(usize, 2), short_rec.calls);

    // A zero limit says it always.
    var zero = Notifier.init(a);
    defer zero.deinit();
    zero.enabled = true;
    zero.threshold_ms = 0;
    zero.kind = .bell;
    var zero_rec = Rec{};
    zero.sink = sinkOf(&zero_rec);
    try std.testing.expect((try zero.note(.idle, "Desk", 0)) != null);
    try std.testing.expectEqual(@as(usize, 1), zero_rec.calls);
}

test "PZZ-14: nothing while the terminal holds the focus and reports it" {
    const a = std.testing.allocator;
    var n = Notifier.init(a);
    defer n.deinit();
    n.enabled = true;
    n.kind = .kitty;
    n.setFocusReports(true);
    var rec = Rec{};
    n.sink = sinkOf(&rec);
    n.onFocus(true);
    try std.testing.expect((try n.note(.idle, "Desk", 60_000)) == null);
    try std.testing.expectEqual(@as(usize, 0), rec.calls);
    // It unfocused: the same change is now reported.
    n.onFocus(false);
    try std.testing.expect((try n.note(.idle, "Desk", 60_000)) != null);
    // A terminal that does not report its focus is never "focused".
    var unknown = Notifier.init(a);
    defer unknown.deinit();
    unknown.enabled = true;
    unknown.kind = .kitty;
    var unknown_rec = Rec{};
    unknown.sink = sinkOf(&unknown_rec);
    unknown.onFocus(true);
    try std.testing.expect((try unknown.note(.idle, "Desk", 60_000)) != null);
    try std.testing.expectEqual(@as(usize, 1), unknown_rec.calls);
}

test "PZZ-14: a control character in a title cannot end a sequence early" {
    const a = std.testing.allocator;
    const dirty = "Desk\x07\x1b]9;fake\x1b\\needs";
    const safe = try label(a, dirty);
    defer a.free(safe);
    try std.testing.expectEqualStrings("Deskfakeneeds", safe);

    var kitty = Notifier.init(a);
    defer kitty.deinit();
    kitty.enabled = true;
    kitty.kind = .kitty;
    var rec = Rec{};
    kitty.sink = sinkOf(&rec);
    const seq = (try kitty.note(.idle, dirty, 60_000)).?;
    // One sequence, one terminator, and no stray BEL or ESC inside it.
    try std.testing.expectEqualStrings("\x1b]777;notify;Deskfakeneeds;done\x1b\\", seq);
    var esc: usize = 0;
    var bel: usize = 0;
    for (seq) |byte| switch (byte) {
        0x1b => esc += 1,
        0x07 => bel += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), esc);
    try std.testing.expectEqual(@as(usize, 0), bel);

    var wt = Notifier.init(a);
    defer wt.deinit();
    wt.enabled = true;
    wt.kind = .windows_terminal;
    var wt_rec = Rec{};
    wt.sink = sinkOf(&wt_rec);
    const osc9 = (try wt.note(.idle, dirty, 60_000)).?;
    try std.testing.expectEqualStrings("\x1b]9;4;0;Deskfakeneeds\x07", osc9);
    var wt_esc: usize = 0;
    for (osc9) |byte| if (byte == 0x1b) wt_esc += 1;
    try std.testing.expectEqual(@as(usize, 1), wt_esc);
}

test "PZZ-14: the optional command runs without a shell and with the two words" {
    const a = std.testing.allocator;
    var n = Notifier.init(a);
    defer n.deinit();
    n.enabled = true;
    n.kind = .bell;
    n.command = &.{ "notify-send", "--" };
    var rec = Rec{};
    n.sink = sinkOf(&rec);
    _ = (try n.note(.needs_you, "Desk", 0));
    try std.testing.expectEqual(@as(usize, 1), rec.spawns);
    const args = n.spawned.?;
    try std.testing.expectEqual(@as(usize, 4), args.len);
    try std.testing.expectEqualStrings("notify-send", args[0]);
    try std.testing.expectEqualStrings("--", args[1]);
    try std.testing.expectEqualStrings("Desk", args[2]);
    try std.testing.expectEqualStrings(words.needs_you, args[3]);
    // No shell word anywhere in the argv.
    for (args) |arg| {
        try std.testing.expect(!std.mem.eql(u8, arg, "sh"));
        try std.testing.expect(!std.mem.eql(u8, arg, "-c"));
        try std.testing.expect(!std.mem.eql(u8, arg, "bash"));
    }
}

test "PZZ-14: a command that never ends is killed, the session goes on" {
    var rec = Rec{};
    const sink: Sink = .{ .write = Rec.write, .run = Rec.run };
    // `sleep 30` with a 20 ms grace: the call comes back long before the
    // command ends, so the session is not held up by it.
    const start = iog.unixMilli();
    spawnDetached(&sink, &.{ "/bin/sleep", "30" }, 20);
    const spent = @as(u64, @intCast(iog.unixMilli() - start));
    try std.testing.expect(spent < 5_000);
}

test "PZZ-14: the terminal is read from the variables the terminals set" {
    const wt = std.StaticStringMap([]const u8).initComptime(.{
        .{ "WT_SESSION", "0123" },
        .{ "TERM_PROGRAM", "WezTerm" },
    });
    try std.testing.expectEqual(Kind.windows_terminal, detect(wt.get));
    const kitty = std.StaticStringMap([]const u8).initComptime(.{.{ "KITTY_WINDOW_ID", "1" }});
    try std.testing.expectEqual(Kind.kitty, detect(kitty.get));
    const konsole = std.StaticStringMap([]const u8).initComptime(.{.{ "TERM_PROGRAM", "konsole" }});
    try std.testing.expectEqual(Kind.kitty, detect(konsole.get));
    const none = std.StaticStringMap([]const u8).initComptime(.{});
    try std.testing.expectEqual(Kind.bell, detect(none.get));
}

test "PZZ-14: the text is the session's title and the word, never the chat" {
    const a = std.testing.allocator;
    const full = try text(a, "Desk", words.done);
    defer a.free(full);
    try std.testing.expectEqualStrings("Desk done", full);
    const bare = try text(a, "", words.needs_you);
    defer a.free(bare);
    try std.testing.expectEqualStrings("needs you", bare);
}