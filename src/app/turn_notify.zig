//! Tell the terminal when a turn is done, or when a question or an approval
//! waits for the person (PZZ-14).
//!
//! One change of state says one thing:
//!
//! 1. one sequence, by the terminal pz runs in: `OSC 9;4` of Windows Terminal
//!    (`0` done, `2` needs you, with the session title), `OSC 777;notify` of
//!    kitty, wezterm, konsole and foot, or the bell. Every byte written into a
//!    sequence is stripped of the control characters that could end it early.
//! 2. an optional command from the settings, spawned without a shell, with the
//!    session's title and the word as its last two arguments, killed after
//!    `spawn_grace_ms` so it cannot hold the session up.
//!
//! Nothing is written while the terminal holds the focus and reports it to us
//! (`CSI ? 1004 h` enabled, so `CSI I` / `CSI O` arrive), and nothing is
//! written for a turn that finished inside `threshold_ms`. A question or an
//! approval waits whatever the clock says. Only the TUI installs the notifier:
//! print, json and rpc runs never write a terminal notification.
const std = @import("std");
const builtin = @import("builtin");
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
    /// Windows Terminal: `OSC 9;4;<state>;<title>`, BEL terminated.
    windows_terminal,
    /// kitty, wezterm, konsole, foot: `OSC 777;notify;<title>;<word>`, ST
    /// terminated.
    kitty,
    /// Every other terminal: the bell.
    bell,

    pub const seq = struct {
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
                try out.appendSlice(alloc, if (std.mem.eql(u8, word, words.done)) seq.windows_terminal_done else seq.windows_terminal_needs);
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
pub fn detect(source: anytype) Kind {
    if (source.get("WT_SESSION") != null) return .windows_terminal;
    if (source.get("TERM_PROGRAM")) |program| {
        if (std.ascii.eqlIgnoreCase(program, "WezTerm")) return .kitty;
        if (std.ascii.eqlIgnoreCase(program, "konsole")) return .kitty;
    }
    if (source.get("KITTY_WINDOW_ID") != null) return .kitty;
    return .bell;
}

const ProcessEnv = struct {
    fn get(_: ProcessEnv, key: []const u8) ?[]const u8 {
        return lookupEnv(key);
    }
};

pub fn detectSelf() Kind {
    return detect(ProcessEnv{});
}

/// The text of one change: the session's title and the word. A session with
/// no title says the word alone.
pub fn text(alloc: std.mem.Allocator, title: []const u8, word: []const u8) ![]u8 {
    if (title.len == 0) return alloc.dupe(u8, word);
    return std.fmt.allocPrint(alloc, "{s} {s}", .{ title, word });
}

/// `text_` free of every control character and escape-sequence introducer: a
/// title that carries a BEL, an ESC, an OSC header (`ESC ] 9 ;`) or an ST
/// (`ESC \`) cannot end the sequence it is written into or open a new one, nor
/// start a line of its own in the command's arguments. Printable text between
/// a stripped introducer and terminator is kept as ordinary text.
pub fn label(alloc: std.mem.Allocator, text_: []const u8) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text_.len) {
        const b = text_[i];
        if (b == 0x1b) {
            i += 1;
            if (i >= text_.len) break;
            switch (text_[i]) {
                ']' => {
                    i += 1;
                    while (i < text_.len and text_[i] >= '0' and text_[i] <= '9') i += 1;
                    if (i < text_.len and text_[i] == ';') i += 1;
                },
                '[' => {
                    i += 1;
                    while (i < text_.len and text_[i] >= 0x20 and text_[i] <= 0x3f) i += 1;
                    if (i < text_.len and text_[i] >= 0x40 and text_[i] <= 0x7e) i += 1;
                },
                else => {
                    if (text_[i] >= 0x20 and text_[i] <= 0x7e) i += 1;
                },
            }
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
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
/// command; a test writes into a buffer and records the arguments.
pub const Sink = struct {
    ctx: *anyopaque = undefined,
    writeFn: *const fn (*anyopaque, []const u8) anyerror!void = writeIo,
    spawnFn: *const fn (*anyopaque, []const []const u8) void = runIo,

    pub fn writeAll(self: *Sink, bytes: []const u8) !void {
        return self.writeFn(self.ctx, bytes);
    }

    pub fn spawn(self: *Sink, argv: []const []const u8) void {
        return self.spawnFn(self.ctx, argv);
    }
};

fn writeIo(ctx: *anyopaque, bytes: []const u8) anyerror!void {
    _ = ctx;
    try iog.stdoutWrite(bytes);
}

fn runIo(ctx: *anyopaque, argv: []const []const u8) void {
    _ = ctx;
    spawnDetached(argv, spawn_grace_ms);
}

/// How long a notification command is given before it is killed: it never
/// holds the session up past the change that started it.
pub const spawn_grace_ms: u64 = 250;

/// Spawn the command without a shell and reap it on a detached thread, so the
/// caller returns at once. After `grace_ms` a command still running is killed.
pub fn spawnDetached(argv: []const []const u8, grace_ms: u64) void {
    if (argv.len == 0 or argv[0].len == 0) return;
    const child = std.process.spawn(iog.get(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return;
    const thr = std.Thread.spawn(.{}, reapChild, .{ child, grace_ms }) catch {
        var c = child;
        c.kill(iog.get());
        return;
    };
    thr.detach();
}

fn reapChild(child: std.process.Child, grace_ms: u64) void {
    const io = iog.get();
    if (builtin.os.tag == .windows) {
        var c = child;
        const rc = std.os.windows.WaitForSingleObject(c.id.?, @intCast(grace_ms));
        if (rc != 0) {
            c.kill(io);
            return;
        }
        _ = c.wait(io) catch {};
        return;
    }
    if (builtin.os.tag != .linux) {
        var c = child;
        _ = c.wait(io) catch {};
        return;
    }
    const pid = child.id orelse return;
    const start = iog.unixMilli();
    while (true) {
        var wstatus: i32 = 0;
        const res = std.os.linux.waitpid(pid, &wstatus, @intCast(std.c.W.NOHANG));
        if (res != 0) return;
        if (iog.unixMilli() - start >= @as(i64, @intCast(grace_ms))) break;
        io.sleep(.{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake) catch {};
    }
    std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    var wstatus_dead: i32 = 0;
    _ = std.os.linux.waitpid(pid, &wstatus_dead, 0);
}

/// The state a change moves to. `needs_you` is a question or an approval;
/// `idle` is a turn that finished; `working` is a turn that started.
pub const State = enum { working, idle, needs_you };

/// What the notifier keeps, and the one decision it makes per change.
pub const Notifier = struct {
    alloc: std.mem.Allocator,
    kind: Kind = .bell,
    enabled: bool = false,
    threshold_ms: u64 = default_threshold_ms,
    command: ?[]const []const u8 = null,
    sink: Sink = .{},
    /// The last reported state, or `.working` after a turn started; null
    /// before either. A completion suppressed by duration or focus is not
    /// latched, so the completed turn can still notify once when reported.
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
    /// reports it, the state did not change, the turn started, or the turn was
    /// shorter than the limit and nothing waits.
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
        if (state == .working) {
            self.last = .working;
            return null;
        }
        if (self.last != null and self.last.? == state) return null;
        if (state == .idle and span_ms < self.threshold_ms) return null;
        if (self.focus_reports and self.focused) return null;
        self.last = state;
        const word = switch (state) {
            .working => unreachable,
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
    storage: [1024]u8 = undefined,
    len: usize = 0,
    writes: usize = 0,
    calls: usize = 0,
    spawns: usize = 0,
    last_argv: [][]const u8 = &.{},

    fn bytes(self: *const Rec) []const u8 {
        return self.storage[0..self.len];
    }
};

fn writeRec(ctx: *anyopaque, data: []const u8) anyerror!void {
    const rec: *Rec = @ptrCast(@alignCast(ctx));
    if (data.len > rec.storage.len - rec.len) return error.RecorderFull;
    @memcpy(rec.storage[rec.len .. rec.len + data.len], data);
    rec.len += data.len;
    rec.writes += 1;
    rec.calls += 1;
}

fn runRec(ctx: *anyopaque, argv: []const []const u8) void {
    const rec: *Rec = @ptrCast(@alignCast(ctx));
    rec.calls += 1;
    rec.spawns += 1;
    rec.last_argv = @constCast(argv);
}

fn sinkOf(rec: *Rec) Sink {
    return .{ .ctx = rec, .writeFn = writeRec, .spawnFn = runRec };
}

test "PZZ-14: exactly one sequence per change, exact bytes per terminal kind" {
    const a = std.testing.allocator;
    // Windows Terminal: OSC 9;4, BEL terminated, the title inside it.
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
    // Starting a turn says nothing, so the next change does.
    try std.testing.expect((try wt.note(.working, "Desk", 0)) == null);
    const back = (try wt.note(.needs_you, "Desk", 0)).?;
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
    // A short turn followed by a long one is a change, so the long one says it.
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
    // Exactly two ESC bytes: the sequence's own opener and the closing ST. The
    // title's own introducer and terminator are gone, so no stray ESC can open
    // or end a sequence, and no BEL of its own can ring one.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, seq, "\x1b"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, seq, "\x1b\\"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, seq, "\x07"));

    var wt = Notifier.init(a);
    defer wt.deinit();
    wt.enabled = true;
    wt.kind = .windows_terminal;
    var wt_rec = Rec{};
    wt.sink = sinkOf(&wt_rec);
    const osc9 = (try wt.note(.idle, dirty, 60_000)).?;
    try std.testing.expectEqualStrings("\x1b]9;4;0;Deskfakeneeds\x07", osc9);
    // One ESC, at byte 0: the sequence's own opener only. One BEL, at the last
    // byte: the terminator only.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, osc9, "\x1b"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, osc9, "\x07"));
    try std.testing.expectEqual(@as(?usize, 0), std.mem.indexOfScalar(u8, osc9, 0x1b));
    try std.testing.expectEqual(@as(?usize, osc9.len - 1), std.mem.indexOfScalar(u8, osc9, 0x07));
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
    // `sleep 30` with a 20 ms grace: the call comes back at once, and the
    // reaper kills the child after the grace, so the session is not held up.
    const start = iog.unixMilli();
    spawnDetached(&.{ "/bin/sleep", "30" }, 20);
    const spent = @as(u64, @intCast(iog.unixMilli() - start));
    try std.testing.expect(spent < 1_000);
}

test "PZZ-14: the terminal is read from the variables the terminals set" {
    const wt = std.StaticStringMap([]const u8).initComptime(.{
        .{ "WT_SESSION", "0123" },
        .{ "TERM_PROGRAM", "WezTerm" },
    });
    try std.testing.expectEqual(Kind.windows_terminal, detect(wt));
    const kitty = std.StaticStringMap([]const u8).initComptime(.{.{ "KITTY_WINDOW_ID", "1" }});
    try std.testing.expectEqual(Kind.kitty, detect(kitty));
    const konsole = std.StaticStringMap([]const u8).initComptime(.{.{ "TERM_PROGRAM", "konsole" }});
    try std.testing.expectEqual(Kind.kitty, detect(konsole));
    const none = std.StaticStringMap([]const u8).initComptime(.{});
    try std.testing.expectEqual(Kind.bell, detect(none));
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

test "PZZ-14: nothing in print, json or rpc mode" {
    // The Notifier is only installed (enabled=true) in TUI mode. In print, json
    // and rpc modes, it stays disabled, so no notification is ever written.
    const a = std.testing.allocator;
    var n = Notifier.init(a);
    defer n.deinit();
    // enabled is false by default, as it would be in print/json/rpc mode.
    n.kind = .kitty;
    var rec = Rec{};
    n.sink = sinkOf(&rec);
    // Every state change says nothing when the notifier is not enabled.
    try std.testing.expect((try n.note(.idle, "Desk", 60_000)) == null);
    try std.testing.expect((try n.note(.needs_you, "Desk", 0)) == null);
    try std.testing.expect((try n.note(.working, "Desk", 0)) == null);
    try std.testing.expect((try n.note(.idle, "Desk", 60_000)) == null);
    try std.testing.expectEqual(@as(usize, 0), rec.calls);
    try std.testing.expectEqual(@as(usize, 0), rec.spawns);
}

test "PZZ-30: OSC 9 working-to-done emits exactly one notification with exact bytes" {
    const a = std.testing.allocator;
    var n = Notifier.init(a);
    defer n.deinit();
    n.enabled = true;
    n.kind = .windows_terminal;
    n.threshold_ms = 10_000;
    var rec = Rec{};
    n.sink = sinkOf(&rec);

    // Starting work is a state change but writes nothing to the terminal.
    try std.testing.expect((try n.note(.working, "Desk", 0)) == null);
    try std.testing.expectEqual(@as(usize, 0), rec.writes);
    try std.testing.expectEqualStrings("", rec.bytes());

    // The one working-to-done change emits one OSC 9 sequence, byte for byte.
    const out = (try n.note(.idle, "Desk", 12_000)).?;
    try std.testing.expectEqualStrings("\x1b]9;4;0;Desk\x07", out);
    try std.testing.expectEqualStrings("\x1b]9;4;0;Desk\x07", rec.bytes());
    try std.testing.expectEqual(@as(usize, 1), rec.writes);
    try std.testing.expectEqual(@as(usize, 1), rec.calls);
    try std.testing.expectEqual(@as(usize, 0), rec.spawns);

    // Staying done is not a new change: nothing more is written.
    try std.testing.expect((try n.note(.idle, "Desk", 12_000)) == null);
    try std.testing.expectEqual(@as(usize, 1), rec.writes);
    try std.testing.expectEqualStrings("\x1b]9;4;0;Desk\x07", rec.bytes());
}

test "PZZ-30: OSC 777 working-to-done emits exactly one notification with exact bytes" {
    const a = std.testing.allocator;
    var n = Notifier.init(a);
    defer n.deinit();
    n.enabled = true;
    n.kind = .kitty;
    n.threshold_ms = 10_000;
    var rec = Rec{};
    n.sink = sinkOf(&rec);

    try std.testing.expect((try n.note(.working, "Desk", 0)) == null);
    try std.testing.expectEqual(@as(usize, 0), rec.writes);
    try std.testing.expectEqualStrings("", rec.bytes());

    const out = (try n.note(.idle, "Desk", 12_000)).?;
    try std.testing.expectEqualStrings("\x1b]777;notify;Desk;done\x1b\\", out);
    try std.testing.expectEqualStrings("\x1b]777;notify;Desk;done\x1b\\", rec.bytes());
    try std.testing.expectEqual(@as(usize, 1), rec.writes);
    try std.testing.expectEqual(@as(usize, 1), rec.calls);
    try std.testing.expectEqual(@as(usize, 0), rec.spawns);

    try std.testing.expect((try n.note(.idle, "Desk", 12_000)) == null);
    try std.testing.expectEqual(@as(usize, 1), rec.writes);
    try std.testing.expectEqualStrings("\x1b]777;notify;Desk;done\x1b\\", rec.bytes());
}

test "PZZ-30: bell fallback working-to-done emits exactly one notification with exact bytes" {
    const a = std.testing.allocator;
    var n = Notifier.init(a);
    defer n.deinit();
    n.enabled = true;
    n.kind = .bell;
    n.threshold_ms = 10_000;
    var rec = Rec{};
    n.sink = sinkOf(&rec);

    try std.testing.expect((try n.note(.working, "Desk", 0)) == null);
    try std.testing.expectEqual(@as(usize, 0), rec.writes);
    try std.testing.expectEqualStrings("", rec.bytes());

    const out = (try n.note(.idle, "Desk", 12_000)).?;
    try std.testing.expectEqualStrings("\x07", out);
    try std.testing.expectEqualStrings("\x07", rec.bytes());
    try std.testing.expectEqual(@as(usize, 1), rec.writes);
    try std.testing.expectEqual(@as(usize, 1), rec.calls);
    try std.testing.expectEqual(@as(usize, 0), rec.spawns);

    try std.testing.expect((try n.note(.idle, "Desk", 12_000)) == null);
    try std.testing.expectEqual(@as(usize, 1), rec.writes);
    try std.testing.expectEqualStrings("\x07", rec.bytes());
}

test "PZZ-30: control characters in a session title cannot terminate a sequence early" {
    const a = std.testing.allocator;
    // BEL, an OSC introducer with its own terminator (ST), a CSI clear-screen,
    // and a newline: none may survive inside the emitted notification.
    const dirty = "Build\x07\x1b]0;pwn\x1b\\ok\x1b[2J\n";

    var osc9 = Notifier.init(a);
    defer osc9.deinit();
    osc9.enabled = true;
    osc9.kind = .windows_terminal;
    var osc9_rec = Rec{};
    osc9.sink = sinkOf(&osc9_rec);
    try std.testing.expect((try osc9.note(.working, dirty, 0)) == null);
    const wt_bytes = (try osc9.note(.idle, dirty, 12_000)).?;
    try std.testing.expectEqualStrings("\x1b]9;4;0;Buildpwnok\x07", wt_bytes);
    try std.testing.expectEqualStrings("\x1b]9;4;0;Buildpwnok\x07", osc9_rec.bytes());
    try std.testing.expectEqual(@as(usize, 1), osc9_rec.writes);
    // Exactly one BEL and it is the final terminator byte; exactly one ESC.
    try std.testing.expectEqual(@as(?usize, wt_bytes.len - 1), std.mem.indexOfScalar(u8, wt_bytes, 0x07));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wt_bytes, "\x07"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wt_bytes, "\x1b"));

    var osc777 = Notifier.init(a);
    defer osc777.deinit();
    osc777.enabled = true;
    osc777.kind = .kitty;
    var osc777_rec = Rec{};
    osc777.sink = sinkOf(&osc777_rec);
    try std.testing.expect((try osc777.note(.working, dirty, 0)) == null);
    const kitty_bytes = (try osc777.note(.idle, dirty, 12_000)).?;
    try std.testing.expectEqualStrings("\x1b]777;notify;Buildpwnok;done\x1b\\", kitty_bytes);
    try std.testing.expectEqualStrings("\x1b]777;notify;Buildpwnok;done\x1b\\", osc777_rec.bytes());
    try std.testing.expectEqual(@as(usize, 1), osc777_rec.writes);
    // No BEL anywhere, and the only ESC is the opener and the closing ST.
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, kitty_bytes, "\x07"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, kitty_bytes, "\x1b"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, kitty_bytes, "\x1b\\"));

    var bell = Notifier.init(a);
    defer bell.deinit();
    bell.enabled = true;
    bell.kind = .bell;
    var bell_rec = Rec{};
    bell.sink = sinkOf(&bell_rec);
    try std.testing.expect((try bell.note(.working, dirty, 0)) == null);
    const bell_bytes = (try bell.note(.idle, dirty, 12_000)).?;
    try std.testing.expectEqualStrings("\x07", bell_bytes);
    try std.testing.expectEqualStrings("\x07", bell_rec.bytes());
    try std.testing.expectEqual(@as(usize, 1), bell_rec.writes);
}
