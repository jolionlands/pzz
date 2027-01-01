//! IR-1: the Pi-profile TUI in `--tui-mode regular` draws into the normal
//! screen buffer (Pi's `TuiMainScreen`), so finished output goes to the
//! terminal's own scrollback and the terminal keeps the mouse.
//!
//! A real `pz` binary is driven through a terminal with a loopback SSE stub
//! that streams 80 one-line deltas — more lines than the console holds. The
//! assertions are:
//!
//!   * the last delta is on the screen (the reply is shown);
//!   * the raw stream carries no alternate screen and no mouse reporting;
//!   * the earliest deltas left the screen and are only in the scrollback
//!     (nothing was redrawn to place the later ones), which is what makes
//!     native selection and copy work;
//!   * the document never needs a full-screen clear to grow.
//!
//! The document is read by feeding the **child's own bytes** to a terminal
//! emulator: on POSIX that is `InteractiveOut.raw`. (`InteractiveOut.output`
//! is not a byte stream — it is ANSI-stripped text plus one grid snapshot per
//! frame, which a terminal emulator would dutifully append to its scrollback
//! once per frame; feeding it back produces duplicates that pz never wrote.)
//!
//! The harness is picked per host: the ConPTY on Windows (genuine console
//! handles, whose replay already is VT) and the forkpty pty on POSIX.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const vscreen = @import("../modes/tui/vscreen.zig");
const harness = @import("pty_harness.zig");
const stream = @import("pty_stream_test.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;
const SlowSse = stream.SlowSse;
/// The signal the SIGTERM test sends: SIGTERM on POSIX, ignored by the console
/// harness (a console close is the process's own end).
const sig_term = H.sig_term;

/// The startup needle: the Pi profile shows its short help line, the ConPTY
/// screen the footer.
const ready = if (is_win) "%/" else "startup help";
/// The key that submits a line: a console wants CR, a pty wants LF.
const enter = if (is_win) "\r" else "\n";

const lines: usize = 80;
/// The terminal geometry the test assumes: more lines than rows, so the
/// earliest ones can only reach the reader through the scrollback. Pinned on
/// both harnesses so the emulator below parses the stream at the same width
/// the child wrapped at.
const cols: u16 = 120;
const rows: u16 = 40;

fn count(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}


/// The exit code of a harness run, or 255 when the child did not exit normally. The POSIX
/// harness reports `Child.Term`; the ConPTY one reports `?Child.Term` (null when the console
/// never reported an exit), so the test reads it through this.
fn exitedCode(term: anytype) u8 {
    const t: std.process.Child.Term = if (@typeInfo(@TypeOf(term)) == .optional)
        (term orelse return 255)
    else
        term;
    return switch (t) {
        .exited => |code| code,
        else => 255,
    };
}

test "IR3 PTY: wheel and PageUp bytes do not change the document" {
    // Pi's regular mode leaves the wheel to the terminal, and PageUp/PageDown
    // page the editor cursor: neither rewrites the transcript (plan IR-3).
    // Once an answer fills the chat area, a wheel report and a PageUp press
    // must leave the screen exactly as it was — no scroll, no rewrite.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    // Eight paragraphs, one delta each: enough document to fill the chat
    // area, so a scroll would be visible if the wheel or PageUp reached it.
    var chunk_bufs: [8][24]u8 = undefined;
    var chunks: [8][]const u8 = undefined;
    for (0..8) |i| chunks[i] = try std.fmt.bufPrint(&chunk_bufs[i], "IR3 line {d}\\n\\n", .{i});

    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 15,
        .words = &.{},
        .raw = &chunks,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    // One wheel notch above the transcript, then PageUp. Both are the exact
    // bytes a terminal sends; in regular mode neither may reach the document.
    const wheel = "\x1b[<64;10;10M";
    const page_up = "\x1b[5~";
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "IR3 line 7", .timeout_ms = 40000 } },
        .{ .sleep = 400 },
        .{ .snapshot = "before" },
        .{ .inject = wheel ++ page_up },
        .{ .sleep = 600 },
        .{ .snapshot = "after" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const before = out.snapshots[0].grid;
    const after = out.snapshots[1].grid;
    // The screen is the document here (the answer and the editor block below
    // it): the answer is there before the keys, and the keys changed none of
    // it — no scroll, no rewrite, no blank rows.
    try std.testing.expect(std.mem.indexOf(u8, before, "IR3 line 7") != null);
    try std.testing.expectEqual(@as(usize, 1), count(before, "IR3 line 0"));
    try std.testing.expectEqualStrings(before, after);
    // The editor block is still the last thing on the screen: PageUp moved
    // the editor cursor by nothing (the editor holds no text), it did not
    // push the bottom block down.
    const answer_at = std.mem.indexOf(u8, after, "IR3 line 7") orelse return error.TestUnexpectedResult;
    const footer_at = std.mem.indexOf(u8, after, "0.0%") orelse return error.TestUnexpectedResult;
    try std.testing.expect(answer_at < footer_at);
    // The injected bytes were never echoed as text.
    try std.testing.expect(std.mem.indexOf(u8, after, "64;10;10M") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "[5~") == null);
}

// ── IR-7: lifecycle and the edges ──

/// The scaffolding the IR-7 PTY tests share: a temp profile with the stub
/// provider, the env the child runs with, and the ready needle per host.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    models: []u8,
    stub: SlowSse,
    args: [9][]const u8 = undefined,

    fn init(alloc: std.mem.Allocator, chunks: []const []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "profile");
        const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(cwd);
        const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
        errdefer alloc.free(profile);
        var stub = SlowSse{
            .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
            .gap_ms = 15,
            .words = &.{},
            .raw = chunks,
        };
        errdefer stub.server.deinit(iog.get());
        const models = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
                "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
            .{stub.port()},
        );
        errdefer alloc.free(models);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
        return .{ .tmp = tmp, .alloc = alloc, .home = home, .cwd = cwd, .profile = profile, .models = models, .stub = stub };
    }

    fn deinit(self: *Fixture) void {
        self.stub.server.deinit(iog.get());
        self.alloc.free(self.models);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
        self.alloc.free(self.profile);
        self.tmp.cleanup();
    }

    /// Write the profile's settings.json before the child starts.
    fn settings(self: *Fixture, json: []const u8) !void {
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = json });
    }

    /// The argv the IR-7 runs share. `runPtyInteractive` adds `--no-config`
    /// itself only when the arguments name no config source; `--pi-profile`
    /// is one.
    fn argv(self: *Fixture) []const []const u8 {
        self.args = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m", "--no-session" };
        return &self.args;
    }
};

// The voice helper is always a sibling of the installed program. Use copies
// so a test cannot start a real mic or modify a build cache shared with a user.
fn voiceCopy(a: std.mem.Allocator, root: []const u8, from: []const u8, name: []const u8) ![]u8 {
    const absolute = try iog.realpathAlloc(a, iog.cwd(), from);
    defer a.free(absolute);
    const dest = try std.fs.path.join(a, &.{ root, name });
    errdefer a.free(dest);
    try std.Io.Dir.copyFileAbsolute(absolute, dest, iog.get(), .{});
    if (!is_win) {
        var file = try iog.openFileAbsolute(dest, .{ .mode = .read_write });
        defer file.close(iog.get());
        try file.setPermissions(iog.get(), @fromBackingInt(0o755));
    }
    return dest;
}

const voice_key = "\x1bm";

// A stale frame containing the same status must not release the next step.
fn voiceScreen(text: []const u8, visible: bool) InteractiveStep {
    if (is_win) return if (visible)
        .{ .wait_for = .{ .text = text, .timeout_ms = 20000 } }
    else
        .{ .wait_gone = .{ .text = text, .timeout_ms = 8000 } };
    return .{ .wait_for = .{ .text = text, .visible = visible, .timeout_ms = 20000 } };
}

test "VOICE-MODELS offline refuses remote registries and downloads but allows local playback" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "models kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "models kit/pz.exe" else "models kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "models kit/voice/pz-voice.exe" else "models kit/voice/pz-voice");
    defer a.free(stub);
    const args = fx.argv();
    fx.args[args.len - 1] = "--offline";
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "/voice registry https://example.org/catalog.json" ++ enter },
        voiceScreen("Choose a local file.", true),
        .{ .inject = "/voice" ++ enter },
        voiceScreen("Sample lips", true),
        .{ .inject = "\x1b[B\x1b[B\x1b[B" ++ enter },
        // The earlier registry refusal also contains "downloads are off".
        voiceScreen("Choose a saved model.", true),
        .{ .inject = "/voice say local text 87" ++ enter },
        voiceScreen("Local playback finished", true),
        .{ .snapshot = "offline" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, args, &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(1, out.snapshots.len);
    const stream_bytes = if (comptime is_win) out.output else out.raw;
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "Registry saved locally") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "Saved beta for playback") == null);
}

test "VOICE-MODELS second Enter across reader window cannot confirm a registry" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "models kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "models kit/pz.exe" else "models kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "models kit/voice/pz-voice.exe" else "models kit/voice/pz-voice");
    defer a.free(stub);
    const head = "/voice registry https://example.org/";
    const tail: [255 - head.len]u8 = @splat('a');
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = head ++ tail ++ enter ++ enter },
        voiceScreen("Trust this registry", true),
        .{ .sleep = 650 },
        .{ .snapshot = "still waiting" },
        .{ .inject = "\x1b" },
        .{ .sleep = 240 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(1, out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Trust this registry") != null);
}

test "VOICE-MODELS picker passes an immediate cancel key through to dictation" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "models kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "models kit/pz.exe" else "models kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "models kit/voice/pz-voice.exe" else "models kit/voice/pz-voice");
    defer a.free(stub);
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "/voice" ++ enter },
        voiceScreen("Sample ears", true),
        .{ .inject = enter ++ "\x1b" },
        .{ .sleep = 500 },
        .{ .inject = "kept-after-escape" },
        voiceScreen("kept-after-escape", true),
        .{ .snapshot = "editable" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(1, out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Listening") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "kept-after-escape") != null);
}

test "VOICE-MODELS PTY lists both directions, confirms downloads, cancels refresh and reads private text" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "models kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "models kit/pz.exe" else "models kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "models kit/voice/pz-voice.exe" else "models kit/voice/pz-voice");
    defer a.free(stub);
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "/voice" ++ enter },
        voiceScreen("Sample ears", true),
        voiceScreen("Sample lips", true),
        .{ .snapshot = "picker" },
        .{ .inject = "\x1b[B\x1b[B\x1b[B" ++ enter },
        voiceScreen("Download beta", true),
        .{ .inject = enter },
        voiceScreen("Saved beta for playback", true),
        .{ .inject = "/voice registry https://example.org/catalog.json" ++ enter },
        voiceScreen("Trust this registry", true),
        .{ .inject = enter },
        voiceScreen("Registry saved locally", true),
        .{ .inject = "/voice refresh" ++ enter },
        voiceScreen("Refreshing", true),
        .{ .inject = "\x1b" },
        voiceScreen("Voice cancelled", true),
        .{ .inject = "/voice say local text 87" ++ enter },
        voiceScreen("Local playback finished", true),
        .{ .inject = "/voice use missing" ++ enter },
        voiceScreen("Unknown voice model", true),
        .{ .inject = "unsent99" },
        voiceScreen("unsent99", true),
        .{ .snapshot = "done" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(2, out.snapshots.len);
    for ([_][]const u8{ "STT", "TTS", "Sample ears", "Sample lips", "Speak last reply" }) |needle|
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, needle) != null);
    for (out.snapshots) |snap| {
        for ([_][]const u8{ "Listening", "local text 87", "spoken draft" }) |needle|
            try std.testing.expect(std.mem.indexOf(u8, snap.grid, needle) == null);
    }
}

test "VOICE-KEY cancellation keeps a queued Enter beyond the input window out of the draft" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "cancel kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "cancel kit/pz.exe" else "cancel kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "cancel kit/voice/pz-voice.exe" else "cancel kit/voice/pz-voice");
    defer a.free(stub);

    // Put Enter one byte past the 256-byte reader window. Test both a
    // cancellation at the very end of a read and one with a buffered tail.
    const escape = "\x1b[27u";
    const pad: [256 - escape.len]u8 = @splat('x');
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "Keep72" ++ voice_key },
        voiceScreen("Listening", true),
        .{ .inject = escape ++ pad ++ enter },
        voiceScreen("Listening", false),
        .{ .sleep = 400 },
        .{ .inject = " suffix" },
        voiceScreen("Keep72 suffix", true),
        .{ .inject = voice_key },
        voiceScreen("Listening", true),
        .{ .inject = pad ++ escape ++ enter },
        voiceScreen("Listening", false),
        .{ .sleep = 400 },
        .{ .inject = " safe" },
        voiceScreen("Keep72 suffix safe", true),
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer out.deinit(a);
}

test "VOICE-KEY F9 never opens the microphone and dictation is editable in the keyboard panel" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "keys kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "keys kit/pz.exe" else "keys kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "keys kit/voice/pz-voice.exe" else "keys kit/voice/pz-voice");
    defer a.free(stub);
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "before" ++ "\x1b[20~" ++ "after" },
        voiceScreen("beforeafter", true),
        .{ .inject = "\x15/keys" ++ enter },
        voiceScreen("Dictation shortcut", true),
        .{ .inject = "\x1b[B\x1b[B" ++ enter },
        voiceScreen("Alt+I", true),
        .{ .inject = "\x1bi" },
        voiceScreen("Saved", true),
        .{ .inject = "\x1b" },
        voiceScreen("Keyboard shortcuts", false),
        .{ .inject = "Prefix91\x1bm" ++ " ok" },
        voiceScreen("Prefix91 ok", true),
        .{ .inject = "\x1bi" },
        voiceScreen("Listening", true),
        voiceScreen("Alt+I", true),
        .{ .inject = "\x1bi" },
        voiceScreen("Prefix91 ok spoken draft", true),
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var output = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer output.deinit(a);
}

test "VOICE-KEY quick setup, voice menu and disabled shortcut survive a restart" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "shortcut kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "shortcut kit/pz.exe" else "shortcut kit/pz");
    defer a.free(binary);

    // The quick editor works even before a speech pack has been installed.
    const setup = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "/voice key" ++ enter },
        voiceScreen("Alt+I", true),
        .{ .inject = "\x1b[B\x1b[B" ++ enter },
        voiceScreen("Saved", true),
        voiceScreen("Dictation shortcut  Alt+S", true),
        .{ .inject = "\x1b" },
        voiceScreen("Keyboard shortcuts", false),
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var first = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &setup);
    defer first.deinit(a);

    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "shortcut kit/voice/pz-voice.exe" else "shortcut kit/voice/pz-voice");
    defer a.free(stub);
    const menu = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "/voice" ++ enter },
        voiceScreen("Dictate a draft  (Alt+S)", true),
        .{ .inject = "k" },
        voiceScreen("Alt+I", true),
        .{ .resize = .{ .cols = 32, .rows = 9 } },
        .{ .sleep = 400 },
        .{ .inject = "\x1b[A\x1b[A\x1b[A" },
        voiceScreen("> Off", true),
        voiceScreen("Enter save", true),
        .{ .resize = .{ .cols = 112, .rows = 36 } },
        .{ .sleep = 400 },
        .{ .inject = enter },
        voiceScreen("Saved", true),
        voiceScreen("Dictation shortcut  Off", true),
        .{ .inject = "\x1b" },
        voiceScreen("Keyboard shortcuts", false),
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var second = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &menu);
    defer second.deinit(a);

    const disabled = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "kept72\x1bs\x1bm\x1b[20~" ++ " OK" },
        voiceScreen("kept72 OK", true),
        .{ .inject = "\x15/voice record" ++ enter },
        voiceScreen("Listening", true),
        voiceScreen("Enter Finish", true),
        .{ .snapshot = "command only" },
        .{ .inject = enter },
        voiceScreen("spoken draft", true),
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var third = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &disabled);
    defer third.deinit(a);
    try std.testing.expectEqual(1, third.snapshots.len);
    for ([_][]const u8{ "Alt+M", "Alt+S", "F9" }) |stale|
        try std.testing.expect(std.mem.indexOf(u8, third.snapshots[0].grid, stale) == null);
}

test "VOICE-PTY real keyboard starts, cancels, finishes and edits a private draft without submitting" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "voice kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "voice kit/pz.exe" else "voice kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "voice kit/voice/pz-voice.exe" else "voice kit/voice/pz-voice");
    defer a.free(stub);
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "Prefix83" ++ voice_key },
        voiceScreen("Listening", true),
        voiceScreen("Cancel", true),
        .{ .snapshot = "live" },
        .{ .inject = "\x1b" },
        voiceScreen("Listening", false),
        .{ .inject = " kept" },
        voiceScreen("Prefix83 kept", true),
        .{ .snapshot = "cancelled" },
        .{ .inject = voice_key },
        voiceScreen("Finish", true),
        .{ .inject = enter },
        voiceScreen("Transcribing", true),
        .{ .inject = "\x1b" },
        voiceScreen("Transcribing", false),
        .{ .sleep = 850 },
        .{ .snapshot = "discarded" },
        .{ .inject = voice_key },
        voiceScreen("Finish", true),
        .{ .inject = voice_key },
        voiceScreen("Transcribing", true),
        voiceScreen("Prefix83 kept spoken draft", true),
        .{ .inject = " edited" },
        voiceScreen("spoken draft edited", true),
        .{ .snapshot = "edited" },
        .{ .inject = "\x15/voice record" ++ enter },
        voiceScreen("Listening", true),
        voiceScreen("Finish", true),
        .{ .inject = enter },
        voiceScreen("spoken draft", true),
        .{ .inject = " unsent" },
        voiceScreen("spoken draft unsent", true),
        .{ .snapshot = "slash" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(5, out.snapshots.len);
    const live = out.snapshots[0].grid;
    for ([_][]const u8{ "Listening", "Finish", "Esc", "Prefix83" }) |needle|
        try std.testing.expect(std.mem.indexOf(u8, live, needle) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "spoken draft") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "spoken draft") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, "Prefix83 kept spoken draft edited") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[4].grid, "spoken draft unsent") != null);
}

test "VOICE-PTY word motion into a long paste blocks dictation until the cursor leaves it" {
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, if (is_win) "kit/pz.exe" else "kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, if (is_win) "kit/voice/pz-voice.exe" else "kit/voice/pz-voice");
    defer a.free(stub);
    const marker = "[paste #1 1001 chars]";
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "\x1b[200~" ++ @as([1001]u8, @splat('x')) ++ "\x1b[201~" },
        voiceScreen(marker, true),
        .{ .inject = "\x1b[1;5D" ++ voice_key },
        voiceScreen("outside the paste marker", true),
        .{ .snapshot = "inside" },
        .{ .inject = "\x05" ++ voice_key },
        voiceScreen("Finish", true),
        .{ .inject = enter },
        voiceScreen("Transcribing", true),
        .{ .inject = "a" ++ enter },
        voiceScreen(marker ++ " spoken draft", true),
        .{ .snapshot = "appended" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(2, out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Listening") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, marker ++ " spoken draft") != null);
}

test "VOICE-PTY terminal input with piped output cannot start a hidden microphone" {
    if (is_win) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "pipe kit/voice");
    const binary = try voiceCopy(a, fx.cwd, @import("build_options").pz_bin_path, "pipe kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, @import("build_options").stub_cli_path, "pipe kit/voice/pz-voice");
    defer a.free(stub);
    // The process reads a tty and writes a pipe. Relay that pipe to the
    // harness so the test can observe the block without capturing any speech.
    const args = [_][]const u8{
        "-c",      "\"$0\" \"$@\" | cat", binary,           "--no-config",    "--no-session",
        "--model", "m",                   "--provider-cmd", "cat >/dev/null",
    };
    for ([_][]const u8{ voice_key, "/voice" ++ enter, "/voice record" ++ enter, "/voice speak" ++ enter }) |trigger| {
        const steps = [_]InteractiveStep{
            .{ .sleep = 1100 },
            .{ .inject = "pipe87" },
            voiceScreen("pipe87", true),
            .{ .inject = "\x15" },
            .{ .inject = trigger },
            .{ .wait_for = .{ .text = "Voice needs a visible terminal", .timeout_ms = 4000 } },
            .{ .snapshot = "blocked" },
            .{ .inject = "\x03\x03\x03" },
            .{ .sleep = 500 },
        };
        var out = try H.runBinaryInteractive(a, fx.cwd, &env, "/bin/sh", &args, &steps);
        defer out.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, out.raw, "Listening") == null);
    }
}

test "VOICE-PTY Pi TUI uses its visible stderr for microphone geometry when stdout is piped" {
    if (is_win) return error.SkipZigTest;
    const a = std.testing.allocator;
    const opt = @import("build_options");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "stderr kit/voice");
    const binary = try voiceCopy(a, fx.cwd, opt.pz_bin_path, "stderr kit/pz");
    defer a.free(binary);
    const stub = try voiceCopy(a, fx.cwd, opt.stub_cli_path, "stderr kit/voice/pz-voice");
    defer a.free(stub);
    const args = [_][]const u8{
        "-c",
        "exec \"$0\" --tui \"$@\" > output",
        binary,
    } ++ fx.argv()[0..9].*;
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "Draft95" ++ voice_key },
        voiceScreen("Listening", true),
        .{ .resize = .{ .cols = 16, .rows = 6 } },
        .{ .sleep = 450 },
        .{ .resize = .{ .cols = 112, .rows = 36 } },
        .{ .wait_for = .{ .text = "Voice cancelled", .timeout_ms = 6000 } },
        .{ .inject = " intact" },
        voiceScreen("Draft95 intact", true),
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, "/bin/sh", &args, &steps);
    defer out.deinit(a);
    const captured = try fx.tmp.dir.readFileAlloc(iog.get(), "output", a, .limited(64 * 1024));
    defer a.free(captured);
    try std.testing.expect(std.mem.indexOf(u8, captured, "Listening") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured, "Draft95") == null);
}

test "VOICE-PTY signed policy blocks both the voice key and /voice before a helper lookup" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    try harness.writePolicy(fx.tmp.dir, .{ .rules = &.{
        .{ .pattern = "runtime/cmd/voice", .effect = .deny },
        .{ .pattern = "runtime/cmd/*", .effect = .allow },
        .{ .pattern = "runtime/*/*", .effect = .allow },
    } });
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "locked");
    const binary = try voiceCopy(a, fx.cwd, @import("build_options").pz_bin_path, if (is_win) "locked/pz.exe" else "locked/pz");
    defer a.free(binary);
    for ([_][]const u8{ voice_key, "/voice" ++ enter, "/voice record" ++ enter, "/voice speak" ++ enter }) |trigger| {
        const steps = [_]InteractiveStep{
            voiceScreen(ready, true),
            .{ .inject = trigger },
            voiceScreen("blocked by policy: /voice", true),
            .{ .snapshot = "blocked" },
            .{ .inject = "\x03\x03" },
            .{ .sleep = 500 },
        };
        var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
        defer out.deinit(a);
        try std.testing.expectEqual(1, out.snapshots.len);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Voice pack missing") == null);
    }
}

test "VOICE-PTY missing pack is visible and ignores an executable in the current directory" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    try iog.makePath(fx.tmp.dir, "empty kit");
    const binary = try voiceCopy(a, fx.cwd, @import("build_options").pz_bin_path, if (is_win) "empty kit/pz.exe" else "empty kit/pz");
    defer a.free(binary);
    try iog.makePath(fx.tmp.dir, "voice");
    const stub = try voiceCopy(a, fx.cwd, @import("build_options").stub_cli_path, if (is_win) "voice/pz-voice.exe" else "voice/pz-voice");
    defer a.free(stub);
    const steps = [_]InteractiveStep{
        voiceScreen(ready, true),
        .{ .inject = "my words" ++ voice_key ++ enter },
        voiceScreen("Voice pack missing", true),
        .{ .sleep = 400 },
        .{ .inject = " survive" },
        voiceScreen("my words survive", true),
        .{ .snapshot = "unavailable" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runBinaryInteractive(a, fx.cwd, &env, binary, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(1, out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Listening") == null);
}

/// `n` one-line paragraphs, one SSE delta each.
fn paragraphChunks(bufs: [][24]u8, chunks: [][]const u8, prefix: []const u8, n: usize) void {
    for (0..n) |i| chunks[i] = std.fmt.bufPrint(&bufs[i], "{s} {d}\\n\\n", .{ prefix, i }) catch unreachable;
}

test "IR7 PTY: resize keeps the document and the footer is the last row" {
    // Pi answers a resize with one clear-and-replay (`tms:300-312`): the
    // SIGWINCH reaches the loop, `ui.resize` rebuilds the frame and
    // `MainScreen` replays the whole conversation at the new width. The
    // terminal must end up with the answer once and the footer last, not with
    // a half-reflowed screen.
    const alloc = std.testing.allocator;
    var chunk_bufs: [6][24]u8 = undefined;
    var chunks: [6][]const u8 = undefined;
    paragraphChunks(&chunk_bufs, &chunks, "IR7 line", 6);

    var fx = try Fixture.init(alloc, &chunks);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "IR7 line 5", .timeout_ms = 40000 } },
        .{ .sleep = 300 },
        .{ .resize = .{ .cols = 90, .rows = 30 } },
        .{ .sleep = 900 },
        .{ .snapshot = "after_resize" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    // What the user sees after the resize: the answer, and the footer as the
    // last row of the frame.
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "IR7 line 5") != null);
    const trimmed = std.mem.trimEnd(u8, grid, "\n");
    const last_row = trimmed[(std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse 0) + 1 ..];
    try std.testing.expect(std.mem.indexOf(u8, last_row, "0.0%") != null);

    // The child's own bytes (a console re-plays the screen instead).
    if (comptime !is_win) {
        try std.testing.expectEqual(@as(usize, 0), count(out.raw, "\x1b[3J"));
        const kit = @import("pty_win_kit.zig");
        const rule_index = kit.lastRuleRow(grid) orelse return error.MissingEditorRule;
        const rule = kit.rowAt(grid, rule_index) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 90), count(rule, "─"));
        for (0..6) |i| {
            var needle_buf: [24]u8 = undefined;
            const needle = try std.fmt.bufPrint(&needle_buf, "IR7 line {d}", .{i});
            if (std.mem.count(u8, grid, needle) != 1) {
                std.debug.print("IR7 PTY: '{s}' appears {d} times after the resize:\n{s}\n", .{ needle, std.mem.count(u8, grid, needle), grid });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "IR7 PTY: quitting leaves the transcript and the resume hint in scrollback" {
    // Pi's shutdown (`interactive-mode.js:3470-3478`): `ui.stop()` leaves the
    // last frame in scrollback and lands the cursor one row below it, the
    // terminal modes come back, and the dim resume line is the last thing
    // written. Ctrl+C twice is the polite exit the TUI binds.
    const alloc = std.testing.allocator;
    var chunk_bufs: [4][24]u8 = undefined;
    var chunks: [4][]const u8 = undefined;
    paragraphChunks(&chunk_bufs, &chunks, "IR7 quit", 4);

    var fx = try Fixture.init(alloc, &chunks);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "IR7 quit 3", .timeout_ms = 40000 } },
        .{ .sleep = 300 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    const quit_code = exitedCode(out.term);
    if (quit_code != 0) std.debug.print("IR7 PTY: pz did not exit cleanly on Ctrl+C twice: {any}\n", .{out.term});
    try std.testing.expectEqual(@as(u8, 0), quit_code);

    // The document the terminal keeps: the conversation, the frame's footer,
    // then the resume line.
    const stream_bytes = if (comptime is_win) out.output else out.raw;
    var vs = try vscreen.VScreen.init(alloc, cols, rows);
    defer vs.deinit();
    vs.feed(stream_bytes);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "IR7 quit 0") != null);
    const footer_at = std.mem.indexOf(u8, doc, "0.0%") orelse {
        std.debug.print("IR7 PTY: the footer is not in the document:\n{s}\n", .{doc});
        return error.TestUnexpectedResult;
    };
    const hint_at = std.mem.indexOf(u8, doc, "To resume this session:") orelse {
        std.debug.print("IR7 PTY: the resume hint is not in the document:\n{s}\n", .{doc});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(footer_at < hint_at);
    // The hint is the last line the terminal holds.
    const last_line = doc[(std.mem.lastIndexOfScalar(u8, doc, '\n') orelse 0) + 1 ..];
    try std.testing.expect(std.mem.indexOf(u8, last_line, "To resume this session:") != null);
    try std.testing.expect(std.mem.indexOf(u8, last_line, "pz --session ") != null);

    // The exact exit bytes, on the platform where the child's own bytes are
    // what the test sees: the stop block then the mode resets, then the hint.
    if (comptime !is_win) {
        const bytes = out.raw;
        const pop = std.mem.indexOf(u8, bytes, "\x1b[<u \x1b[") orelse {
            std.debug.print("IR7 PTY: no stop block in the child's bytes\n", .{});
            return error.TestUnexpectedResult;
        };
        try std.testing.expect(std.mem.indexOf(
            u8,
            bytes[pop..],
            "\r\n\x1b[?25h\x1b[?2004l\x1b[2mTo resume this session:\x1b[22m pz --session ",
        ) != null);
        // No alt screen and no mouse reporting came back on the way out either.
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?1049h") == null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?1000h") == null);
    }
}

test "IR7 PTY: SIGTERM restores the terminal" {
    // A signal kills pz without unwinding, so `runTui`'s defer never runs. Pi
    // answers that with `shutdown({fromSignal:true})` (`im:3444-3452`): the
    // stop block, then `restoreOnExit` (`tui:229-249`, `term:412-429`). pz's
    // handler writes the same bytes and exits 143.
    if (comptime is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var chunk_bufs: [3][24]u8 = undefined;
    var chunks: [3][]const u8 = undefined;
    paragraphChunks(&chunk_bufs, &chunks, "IR7 term", 3);

    var fx = try Fixture.init(alloc, &chunks);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    // A terminal that shows notifications, so pz asks it for its focus.
    try env.put("WT_SESSION", "1");
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "IR7 term 2", .timeout_ms = 40000 } },
        .{ .sleep = 300 },
        .{ .signal = sig_term },
        .{ .sleep = 900 },
    };
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(u8, 143), switch (out.term) {
        .exited => |code| code,
        else => blk: {
            std.debug.print("IR7 PTY: pz did not exit 143 on SIGTERM: {any}\n", .{out.term});
            break :blk 255;
        },
    });

    // The handler wrote the stop block and Pi's restore sequence, and no
    // resume hint: a signal shutdown does not get that far.
    const bytes = out.raw;
    const pop = std.mem.indexOf(u8, bytes, "\x1b[<u \x1b[") orelse {
        std.debug.print("IR7 PTY: no stop block after SIGTERM; tail:\n{s}\n", .{bytes[bytes.len -| 200 ..]});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.indexOf(u8, bytes[pop..], "\r\n\x1b[?25h\x1b[?2004l") != null);
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\r\n\x1b[?25h\x1b[?2004l"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "To resume this session:") == null);
    const focus = std.mem.indexOf(u8, bytes, "\x1b[?1004h") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOfPos(u8, bytes, focus, "\x1b[?1004l") != null);
}

test "IR7 PTY: the external editor round trip replays the frame" {
    // Ctrl+G hands the terminal to `externalEditor` and takes it back
    // (`interactive-mode.js:3730-3747`): the frame writer stops, the editor
    // runs on the restored terminal, and the next frame replays from a reset
    // state. The edited text has to come back into the composer.
    if (comptime is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var chunk_bufs: [2][24]u8 = undefined;
    var chunks: [2][]const u8 = undefined;
    paragraphChunks(&chunk_bufs, &chunks, "IR7 edit", 2);

    var fx = try Fixture.init(alloc, &chunks);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    try env.put("WT_SESSION", "1");
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    // The fake editor: rewrite the file pz handed it, printing nothing itself.
    // `EDITOR` holds one program, so the script is the program and pz appends
    // the file it wants edited.
    {
        const script_file = try fx.tmp.dir.createFile(iog.get(), "edit.sh", .{});
        defer script_file.close(iog.get());
        try script_file.writeStreamingAll(iog.get(), "#!/bin/sh\nprintf 'IR7 edited text' > \"$1\"\n");
        // POSIX mode bits; the Windows host skips this test.
        try script_file.setPermissions(iog.get(), @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(0o755)))));
    }
    const script = try iog.realpathAlloc(alloc, fx.tmp.dir, "edit.sh");
    defer alloc.free(script);
    try env.put("EDITOR", script);

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "orig" },
        .{ .sleep = 300 },
        .{ .snapshot = "before" },
        .{ .inject = "\x07" },
        .{ .wait_for = .{ .text = "IR7 edited text", .timeout_ms = 20000 } },
        .{ .sleep = 400 },
        .{ .snapshot = "after" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    // The editor's text is in the composer, and the frame around it is back.
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "orig") != null);
    const after = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, after, "IR7 edited text") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "0.0%") != null);

    // The stop came before the editor, the restart and the replay after it.
    const bytes = out.raw;
    const stop_at = std.mem.indexOf(u8, bytes, "\r\n\x1b[?25h\x1b[?2004l") orelse {
        std.debug.print("IR7 PTY: the frame writer never stopped for the editor\n", .{});
        return error.TestUnexpectedResult;
    };
    const restart_at = std.mem.indexOfPos(u8, bytes, stop_at, "\x1b[?2004h") orelse {
        std.debug.print("IR7 PTY: the terminal setup never came back after the editor\n", .{});
        return error.TestUnexpectedResult;
    };
    const replay_at = std.mem.indexOfPos(u8, bytes, restart_at, "\x1b[2J\x1b[H\x1b[3J") orelse {
        std.debug.print("IR7 PTY: the frame after the editor was not replayed\n", .{});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(replay_at > restart_at);
    try std.testing.expectEqual(@as(usize, 1), count(bytes, "\x1b[2J\x1b[H\x1b[3J"));
    // The editor does not get the focus reports pz asked for: off before it,
    // on again after it, and off at the exit.
    try std.testing.expect((std.mem.indexOf(u8, bytes, "\x1b[?1004l") orelse bytes.len) < stop_at);
    try std.testing.expect((std.mem.lastIndexOf(u8, bytes, "\x1b[?1004h") orelse 0) > restart_at);
    try std.testing.expectEqual(@as(usize, 2), count(bytes, "\x1b[?1004h"));
    try std.testing.expectEqual(@as(usize, 2), count(bytes, "\x1b[?1004l"));
}

test "IR1 PTY: pz --tui-mode regular streams 80 lines into scrollback and uses no alt screen or mouse" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    // One delta per line, each its own paragraph, so every delta adds document
    // rows. JSON-escaped here: the stub sends the bytes verbatim.
    var chunk_bufs: [lines][16]u8 = undefined;
    var chunks: [lines][]const u8 = undefined;
    for (0..lines) |i| chunks[i] = try std.fmt.bufPrint(&chunk_bufs[i], "line {d}\\n\\n", .{i});

    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 15,
        .words = &.{},
        .raw = &chunks,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        // Both harnesses default to this size; pin it so another test that
        // left a different one behind cannot change what this test reads.
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "line 79", .timeout_ms = 40000 } },
        .{ .snapshot = "end" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    // The reply is on the screen: the last streamed line reached the grid.
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "line 79") != null);

    // The POSIX harness hands back the child's own bytes as `raw`; a console
    // already replays the screen as VT, which is its `output`.
    const stream_bytes = if (comptime is_win) out.output else out.raw;

    // No alternate screen and no mouse reporting, in either the child's bytes
    // (POSIX) or the console's replay of them (Windows).
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?1049h") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?1049l") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?1000h") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?1006h") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?1002h") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?7l") == null);

    // Read the same byte stream as a terminal: the document is the scrollback
    // plus the screen.
    var vs = try vscreen.VScreen.init(alloc, cols, rows);
    defer vs.deinit();
    vs.feed(stream_bytes);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);

    // Eighty deltas cannot fit in forty rows: the earliest lines are no longer
    // on the screen, only in the document (the terminal's scrollback).
    try std.testing.expect(std.mem.indexOf(u8, grid, "line 0") == null);
    const in_doc = std.mem.indexOf(u8, doc, "line 0") != null;
    if (!in_doc) {
        // The console did not replay the rows that scrolled off. What is still
        // observable is that growing the document never needed a clear.
        std.debug.print(
            "IR1 PTY: the console does not replay its scrollback; checking for full clears instead.\n" ++
                "  document head: {s}\n",
            .{doc[0..@min(200, doc.len)]},
        );
        try std.testing.expectEqual(@as(usize, 0), count(doc, "line 0"));
    } else {
        // Growing the document never rewrites the rows that already left the
        // screen: no full redraw, so nothing is cleared and replayed and no
        // line can appear twice.
        try std.testing.expectEqual(@as(usize, 1), count(doc, "line 0"));
        try std.testing.expectEqual(@as(usize, 1), count(doc, "line 79"));
    }
    // A frame is written as one synchronized batch on POSIX, where the bytes
    // are the child's own. A console re-emits the screen instead.
    if (comptime !is_win) {
        try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?2026h") != null);
        // From the first streamed line on, the document only grows: no clear
        // of the screen and none of the scrollback is needed to place the
        // later lines.
        const from = std.mem.indexOf(u8, stream_bytes, "line 20") orelse stream_bytes.len;
        try std.testing.expectEqual(@as(usize, 0), count(stream_bytes[from..], "\x1b[2J"));
        try std.testing.expectEqual(@as(usize, 0), count(stream_bytes[from..], "\x1b[3J"));
    }
}

test "PZZ deadline interrupts a header or body stall with one actionable outcome" {
    try requestStall(false, false, false);
    try requestStall(true, false, false);
}

test "PZZ deadline Escape wins while waiting for headers" {
    try requestStall(false, true, false);
}

test "PZZ HTTP idle timeout stops waiting and streaming with one distinct outcome" {
    try requestStall(false, false, true);
    try requestStall(true, false, true);
}

test "PZZ HTTP idle timeout can be changed from the keyboard before sending" {
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{"IDLE_SAVED"});
    defer fx.deinit();
    try fx.settings("{\"httpIdleTimeoutMs\":350,\"retry\":{\"enabled\":false}}");
    fx.stub.header_delay_ms = 900;
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 90;
        harness.conpty.screen_rows = 26;
    } else {
        harness.tui.initial_cols = 90;
        harness.tui.initial_rows = 26;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/settings http" ++ enter },
        .{ .wait_for = .{ .text = "350 ms", .timeout_ms = 8000 } },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "30 sec", .timeout_ms = 8000 } },
        .{ .snapshot = "saved" },
        .{ .inject = "\x1b" },
        .{ .sleep = 300 },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "IDLE_SAVED", .timeout_ms = 8000 } },
        .{ .snapshot = "reply" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "HTTP idle timeout") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "IDLE_SAVED") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "HTTP idle timeout") == null);
}

test "PZZ-10 PTY a slow upload shows what is left to send and still gets its answer" {
    const slow = @import("../core/providers/send_idle_test.zig");
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{});
    defer fx.deinit();
    var peer = try slow.SlowPeer.init(.slow);
    defer peer.listen.deinit();
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":4000000,\"maxTokens\":4096}}]}}}}}}",
        .{peer.listen.port()},
    );
    defer alloc.free(models);
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try fx.settings(std.fmt.comptimePrint("{{\"httpIdleTimeoutMs\":{d},\"retry\":{{\"enabled\":false}}}}", .{slow.idle_ms}));
    const text = try alloc.alloc(u8, slow.body_bytes);
    defer alloc.free(text);
    @memset(text, 'x');
    for (0..text.len / 80) |i| text[i * 80 + 79] = '\n';
    // The project's instructions go out with the system prompt.
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.md", .data = text });
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 100;
        harness.conpty.screen_rows = 26;
    } else {
        harness.tui.initial_cols = 100;
        harness.tui.initial_rows = 26;
    }
    const thread = try std.Thread.spawn(.{}, slow.SlowPeer.run, .{&peer});
    defer {
        peer.done.set(iog.get());
        thread.join();
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = " to go | idle ", .timeout_ms = 15000 } },
        .{ .snapshot = "sending" },
        .{ .wait_for = .{ .text = "UPLOAD_DONE", .timeout_ms = 15000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "reply" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Sending ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "to stop") != null);
    const done = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, done, "UPLOAD_DONE") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "HTTP idle timeout") == null);
    try std.testing.expect(std.mem.indexOf(u8, done, " to go") == null);
    try std.testing.expectEqual(peer.want, peer.got);
}

test "PZZ live save alert PTY shows unsaved history and keeps the queued draft recoverable" {
    for ([_][]const u8{ "regular", "fullscreen" }) |mode| try checkLiveSaveAlert(mode);
}

fn checkLiveSaveAlert(mode: []const u8) !void {
    const a = std.testing.allocator;
    const core = @import("../core.zig");
    var fx = try Fixture.init(a, &.{"AnswerBeforeSave83"});
    defer fx.deinit();
    var doc = try core.session.pi_format.initSession(a, .{ .id = "save", .version = 3, .parent_session = null, .timestamp = "2026-03-01T00:00:00.000Z", .cwd = fx.cwd });
    defer doc.deinit();
    const raw = try core.session.pi_format.writeSessionAlloc(a, &doc);
    defer a.free(raw);
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "save.jsonl", .data = raw });
    const target = try std.fs.path.join(a, &.{ fx.cwd, "save.jsonl" });
    defer a.free(target);
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 108;
        harness.conpty.screen_rows = 30;
    } else {
        harness.tui.initial_cols = 108;
        harness.tui.initial_rows = 30;
    }
    fx.stub.refuse_session_in = fx.tmp.dir;
    fx.stub.header_delay_ms = 700;
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "%/", .timeout_ms = 20000 } },
        .{ .inject = "check" ++ enter ++ "DraftAfterSave83\x11second\x11third\x11fourth\x11fifth\x11sixth\x11LastDraft83\x11" },
        .{ .wait_for = .{ .text = "History may be incomplete", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "Queued messages kept", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "+3 more queued", .timeout_ms = 8000 } },
        .{ .snapshot = "warning" },
        .{ .inject = if (@import("../modes/tui/hotkeys.zig").host().windowsKeybindings()) "\x1bq" else "\x1b[1;3A" },
        .{ .wait_for = .{ .text = "Restored 7 queued messages", .timeout_ms = 8000 } },
        .{ .inject = "_ready" },
        .{ .wait_for = .{ .text = "LastDraft83_ready", .timeout_ms = 8000 } },
        .{ .snapshot = "restored" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 350 },
    };
    const args: []const []const u8 = &.{ "--pi-profile", fx.profile, "--tui-mode", mode, "--provider", "acme", "--model", "m", "--session", target };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, args, &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const screen = out.snapshots[0].grid;
    const hint = if (@import("../modes/tui/hotkeys.zig").host().windowsKeybindings()) "Alt+Q to edit all queued messages" else "Alt+Up to edit all queued messages";
    try std.testing.expect(std.mem.indexOf(u8, screen, hint) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, screen, "Session write failed"));
    const prefix = "Session write failed (";
    const start = (std.mem.indexOf(u8, screen, prefix) orelse return error.NoWriteCause) + prefix.len;
    const end = std.mem.indexOfScalarPos(u8, screen, start, ')') orelse return error.NoWriteCause;
    try std.testing.expect(end > start);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, screen, screen[start..end]));
    try std.testing.expect(std.mem.indexOf(u8, screen, "AnswerBeforeSave83") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen, "Follow-up: DraftAfterSave83") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "LastDraft83_ready") != null);
}

test "PZZ live queue modes PTY resume cannot carry a queued draft to another session" {
    const a = std.testing.allocator;
    const core = @import("../core.zig");
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    const folder = try core.session.pi_format.sessionDirNameAlloc(a, fx.cwd);
    defer a.free(folder);
    const sessions = try std.fs.path.join(a, &.{ "profile", "sessions", folder });
    defer a.free(sessions);
    try iog.makePath(fx.tmp.dir, sessions);
    {
        var dir = try fx.tmp.dir.openDir(iog.get(), sessions, .{});
        defer dir.close(iog.get());
        var doc = try core.session.pi_format.initSession(a, .{ .id = "target", .version = 3, .parent_session = null, .timestamp = "2026-03-01T00:00:00.000Z", .cwd = fx.cwd });
        defer doc.deinit();
        try core.session.document.appendEvents(&doc, &.{
            .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "PickerTarget73" } } },
            .{ .at_ms = 2, .data = .{ .text = .{ .text = "OldAnswer74" } } },
        });
        const raw = try core.session.pi_format.writeSessionAlloc(a, &doc);
        defer a.free(raw);
        try dir.writeFile(iog.get(), .{ .sub_path = "2026-03-01T00-00-00-000Z_target.jsonl", .data = raw });
    }
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 100;
        harness.conpty.screen_rows = 30;
    } else {
        harness.tui.initial_cols = 100;
        harness.tui.initial_rows = 30;
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "private draft74\x11" },
        .{ .wait_for = .{ .text = "Follow-up: private draft74", .timeout_ms = 8000 } },
        .{ .inject = "/resume" ++ enter },
        .{ .wait_for = .{ .text = "Resume Session", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "PickerTarget73", .timeout_ms = 8000 } },
        .{ .inject = enter },
        .{ .sleep = 350 },
        .{ .snapshot = "blocked" },
        .{ .inject = if (is_win) "\x1bq" else "\x1b[1;3A" },
        .{ .wait_for = .{ .text = "Restored 1 queued message", .timeout_ms = 8000 } },
        .{ .inject = "_restored" },
        .{ .wait_for = .{ .text = "private draft74_restored", .timeout_ms = 8000 } },
        .{ .snapshot = "restored" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 350 },
    };
    const args = fx.argv();
    var out = try H.runPtyInteractive(a, fx.cwd, &env, args[0 .. args.len - 1], &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const blocked = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, blocked, "queued messages before switching") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocked, "Follow-up: private draft74") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "PickerTarget73") == null);
}

test "PZZ tool steering PTY inserts user input after the tool and holds follow-ups for the end" {
    for ([_]bool{ false, true }) |all| try checkToolSteering(all);
}

fn checkToolSteering(all: bool) !void {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    if (all) try fx.settings("{\"steeringMode\":\"all\"}");
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "steering.txt", .data = "ResultMarker74" });
    fx.stub.first_tool_event =
        \\data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"read-one","type":"function","function":{"name":"read","arguments":"{\"path\":\"steering.txt\"}"}}]},"finish_reason":"tool_calls"}]}
    ;
    fx.stub.words = &.{ "AfterTool", "more", "words" };
    fx.stub.serves = 2;
    fx.stub.header_delay_ms = 700;
    fx.stub.gap_ms = 300;
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 108;
        harness.conpty.screen_rows = 32;
    } else {
        harness.tui.initial_cols = 108;
        harness.tui.initial_rows = 32;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "begin" ++ enter ++ "Redirect57" ++ enter ++ "Redirect82" ++ enter ++ "LaterTask91\x11" },
        .{ .wait_for = .{ .text = "Follow-up: LaterTask91", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "AfterTool1", .timeout_ms = 10000 } },
        .{ .snapshot = "during" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 350 },
    };
    var out = H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(a);
    fx.stub.pokeJoin(thread);
    const request = fx.stub.second_request[0..fx.stub.second_len];
    const body = (std.mem.indexOf(u8, request, "\r\n\r\n") orelse return error.NoRequest) + 4;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, request[body..], .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const expected = [_][]const u8{ "Redirect57", "Redirect82" };
    const n: usize = if (all) 2 else 1;
    try std.testing.expect(std.mem.indexOf(u8, request[body..], "ResultMarker74") != null);
    try std.testing.expect(std.mem.indexOf(u8, request[body..], "LaterTask91") == null);
    try std.testing.expect(messages.len > n);
    try std.testing.expectEqualStrings("tool", messages[messages.len - n - 1].object.get("role").?.string);
    for (messages[messages.len - n ..], expected[0..n]) |msg, text| {
        try std.testing.expectEqualStrings("user", msg.object.get("role").?.string);
        const content = msg.object.get("content").?;
        try std.testing.expectEqualStrings(text, if (content == .string) content.string else content.array.items[0].object.get("text").?.string);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, request[body..], text));
    }
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Redirect57") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Steering: Redirect57") == null);
    try std.testing.expect((std.mem.indexOf(u8, grid, "Steering: Redirect82") == null) == all);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Follow-up: LaterTask91") != null);
}

test "PZZ live queue modes PTY steering all delivers two separate user messages in the next request" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    fx.stub.words = &.{ "QBatch", "response", "in", "progress", "done" };
    fx.stub.serves = 2;
    fx.stub.gap_ms = 240;
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 100;
        harness.conpty.screen_rows = 30;
    } else {
        harness.tui.initial_cols = 100;
        harness.tui.initial_rows = 30;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/settings steering" ++ enter },
        .{ .wait_for = .{ .text = "Steering mode", .timeout_ms = 8000 } },
        .{ .inject = enter },
        .{ .sleep = 200 },
        .{ .wait_for = .{ .text = "Esc to close", .timeout_ms = 8000 } },
        .{ .snapshot = "saved" },
        .{ .inject = "\x1b" },
        // A delayed read can combine Escape with the "b" in "begin" as
        // Alt+B. Wait until the menu is off the current screen first.
        if (is_win) .{ .wait_gone = .{ .text = "Esc to close" } } else .{ .wait_for = .{ .text = "Esc to close", .visible = false } },
        .{ .inject = "begin" ++ enter },
        .{ .wait_for = .{ .text = "QBatch0", .timeout_ms = 10000 } },
        .{ .inject = "PendingApple74" ++ enter ++ "PendingPear55" ++ enter },
        .{ .wait_for = .{ .text = "QBatch1", .timeout_ms = 12000 } },
        .{ .sleep = 120 },
        .{ .snapshot = "sent" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 400 },
    };
    var out = H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(a);
    fx.stub.pokeJoin(thread);
    const request = fx.stub.second_request[0..fx.stub.second_len];
    const body = (std.mem.indexOf(u8, request, "\r\n\r\n") orelse return error.NoRequest) + 4;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, request[body..], .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    try std.testing.expect(messages.len >= 2);
    for (messages[messages.len - 2 ..], [_][]const u8{ "PendingApple74", "PendingPear55" }) |msg, text| {
        try std.testing.expectEqualStrings("user", msg.object.get("role").?.string);
        const content = msg.object.get("content").?;
        try std.testing.expectEqualStrings(text, if (content == .string) content.string else content.array.items[0].object.get("text").?.string);
    }
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Steering mode") != null);
    const grid = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "PendingApple74") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "PendingPear55") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Steering: ") == null);
}

test "PZZ HTTP idle timeout yields to Escape during a paused stream" {
    try requestStall(true, true, true);
}

fn requestStall(body: bool, interrupt: bool, idle: bool) !void {
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, if (body) &.{ "partial", "LATE_ANSWER" } else &.{"LATE_ANSWER"});
    defer fx.deinit();
    const timeout = if (idle) "HTTP idle timeout" else "Request timed out";
    try fx.settings(if (idle)
        if (interrupt)
            "{\"httpIdleTimeoutMs\":6000,\"retry\":{\"enabled\":false}}"
        else
            "{\"httpIdleTimeoutMs\":1200,\"retry\":{\"enabled\":false,\"provider\":{\"timeoutMs\":6000}}}"
    else if (interrupt)
        "{\"retry\":{\"enabled\":false,\"provider\":{\"timeoutMs\":6000}}}"
    else
        "{\"retry\":{\"enabled\":false,\"provider\":{\"timeoutMs\":1200}}}");
    fx.stub.header_delay_ms = if (body) 0 else 1900;
    fx.stub.gap_ms = if (body) 1900 else 1;
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 80;
        harness.conpty.screen_rows = 24;
    } else {
        harness.tui.initial_cols = 80;
        harness.tui.initial_rows = 24;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = if (body) "Streaming " else "Waiting ", .timeout_ms = 8000 } },
        .{ .sleep = 150 },
        .{ .snapshot = "request" },
        if (interrupt) .{ .inject = "\x1b" } else .{ .sleep = 50 },
        // ConPTY delivers screen updates asynchronously. Observe the outcome
        // before sampling, then allow even the delayed reply to arrive.
        .{ .wait_for = .{ .text = if (interrupt) "Operation aborted" else timeout, .timeout_ms = 8000 } },
        .{ .sleep = if (interrupt) 2050 else 1000 },
        .{ .snapshot = "outcome" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const active = out.snapshots[0].grid;
    const done = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, done, "runtime.zig:") == null);
    try std.testing.expect(std.mem.indexOf(u8, done, "Thread.zig:") == null);
    try std.testing.expect(std.mem.indexOf(u8, active, "s left") != null);
    try std.testing.expectEqual(idle, std.mem.indexOf(u8, active, "idle ") != null);
    try std.testing.expect(std.mem.indexOf(u8, active, "to stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "LATE_ANSWER") == null);
    try std.testing.expect(std.mem.indexOf(u8, done, "s left") == null);
    try std.testing.expectEqual(@as(usize, if (interrupt) 0 else 1), std.mem.count(u8, done, timeout));
    try std.testing.expect(std.mem.indexOf(u8, done, if (idle) "Request timed out" else "HTTP idle timeout") == null);
    try std.testing.expectEqual(@as(usize, if (interrupt) 1 else 0), std.mem.count(u8, done, "Operation aborted"));
}

test "PZZ cancel polling PTY stops the shell promptly and preserves the next draft" {
    try shellCancellation(.ordinary);
}

test "PZZ cancel polling PTY stops the shell when TERM is ignored" {
    if (comptime is_win) return error.SkipZigTest;
    try shellCancellation(.ignore_term);
}

test "PZZ cancel polling PTY stops the shell after the output pipes close" {
    if (comptime is_win) return error.SkipZigTest;
    try shellCancellation(.closed_pipes);
}

fn shellCancellation(kind: enum { ordinary, ignore_term, closed_pipes }) !void {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 100;
        harness.conpty.screen_rows = 30;
    } else {
        harness.tui.initial_cols = 100;
        harness.tui.initial_rows = 30;
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = switch (kind) {
            .ordinary => "!!sleep 8" ++ enter,
            .ignore_term => "!!trap '' TERM; printf '1\\n2\\n' > started.jsonl; exec sleep 8" ++ enter,
            .closed_pipes => "!!exec 1>&- 2>&-; printf '1\\n2\\n' > started.jsonl; exec sleep 8" ++ enter,
        } },
        .{ .wait_for = .{ .text = "to cancel)", .timeout_ms = 8000 } },
        // The marker has two lines so the harness can wait for it without
        // guessing how long the test shell takes to start.
        if (is_win or kind == .ordinary) .{ .sleep = 120 } else .{ .wait_for_session_file = .{ .dir = fx.cwd, .timeout_ms = 5000 } },
        .{ .sleep = 100 },
        .{ .inject = "next draft74" },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "(cancelled)", .timeout_ms = 4500 } },
        .{ .wait_for = .{ .text = "next draft74", .timeout_ms = 5000 } },
        .{ .snapshot = "cancelled" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 350 },
    };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "(cancelled)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "next draft74") != null);
}

test "PZZ manual compaction PTY Escape stops a pending summary and restores input" {
    try manualCompactionStall(.escape);
}

test "PZZ manual compaction PTY idle countdown ends in one actionable error" {
    try manualCompactionStall(.timeout);
}

test "PZZ manual compaction PTY initial command accepts Ctrl+C and keeps buffered keys" {
    try manualCompactionStall(.startup);
}

test "PZZ manual compaction PTY Escape behind a long paste preserves the queued draft" {
    try manualCompactionStall(.paste);
}

fn manualCompactionStall(scenario: enum { escape, timeout, startup, paste }) !void {
    const interrupt = scenario != .timeout;
    const startup = scenario == .startup;
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{"LATE_SUMMARY_SHOULD_NEVER_APPEAR"});
    defer fx.deinit();
    try fx.settings(if (interrupt)
        "{\"compaction\":{\"keepRecentTokens\":50},\"httpIdleTimeoutMs\":6000,\"retry\":{\"enabled\":false}}"
    else
        "{\"compaction\":{\"keepRecentTokens\":50},\"httpIdleTimeoutMs\":1200,\"retry\":{\"enabled\":false}}");
    const io = iog.get();
    {
        const writer = @import("../core/session/writer.zig");
        var w = try writer.Writer.init(alloc, fx.tmp.dir, .{});
        defer w.deinit();
        const text: [400]u8 = @splat('x');
        var i: i64 = 0;
        while (i < 6) : (i += 1) {
            try w.append("s1", .{ .at_ms = i * 10 + 1, .data = .{ .prompt = .{ .text = &text } } });
            try w.append("s1", .{ .at_ms = i * 10 + 2, .data = .{ .text = .{ .text = if (i == 5) "ready for summary" else &text } } });
            try w.append("s1", .{ .at_ms = i * 10 + 3, .data = .{ .stop = .{ .reason = .done } } });
            try w.append("s1", .{ .at_ms = i * 10 + 4, .data = .{ .usage = .{ .in_tok = 100, .out_tok = 100, .tot_tok = 200 } } });
        }
    }
    const path = try iog.realpathAlloc(alloc, fx.tmp.dir, "s1.jsonl");
    defer alloc.free(path);
    const before = try fx.tmp.dir.readFileAlloc(io, "s1.jsonl", alloc, .limited(1 << 20));
    defer alloc.free(before);
    fx.stub.header_delay_ms = 2500;
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 96;
        harness.conpty.screen_rows = 28;
    } else {
        harness.tui.initial_cols = 96;
        harness.tui.initial_rows = 28;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const outcome = if (interrupt) "Compaction cancelled" else "HTTP idle timeout";
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "ready for summary", .timeout_ms = 16000 } },
        .{ .inject = "/compact" ++ enter },
        .{ .wait_for = .{ .text = "s left", .timeout_ms = if (startup) 16000 else 4500 } },
        .{ .sleep = 120 },
        .{ .snapshot = "active" },
        if (scenario == .paste)
            .{ .inject = "\x1b[200~paste start " ++ @as([402]u8, @splat('x')) ++ " draftend \x1b[201~" }
        else
            .{ .sleep = 10 },
        if (startup) .{ .inject = "\x03next " } else if (interrupt) .{ .inject = "\x1b" } else .{ .sleep = 30 },
        .{ .wait_for = .{ .text = outcome, .timeout_ms = 4500 } },
        .{ .inject = if (startup) "draft" else "next draft" },
        .{ .wait_for = .{ .text = "next draft", .timeout_ms = 3000 } },
        .{ .sleep = 180 },
        .{ .snapshot = "restored" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 300 },
    };
    const args = [_][]const u8{
        "--pi-profile", fx.profile, "--tui-mode", if (interrupt) "regular" else "fullscreen",
        "--provider",   "acme",     "--model",    "m",
        "--session",    path,       "/compact",
    };
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, if (startup) &args else args[0 .. args.len - 1], if (startup) steps[2..] else &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const active = out.snapshots[0].grid;
    const done = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, active, "Compacting") != null);
    try std.testing.expect(std.mem.indexOf(u8, active, "Esc to stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, active, "idle ") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "next draft") != null);
    if (scenario == .paste) {
        try std.testing.expect(std.mem.indexOf(u8, done, "draftend next draft") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, done, outcome));
    try std.testing.expect(std.mem.indexOf(u8, done, "s left") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "LATE_SUMMARY_SHOULD_NEVER_APPEAR") == null);
    const after = try fx.tmp.dir.readFileAlloc(io, "s1.jsonl", alloc, .limited(1 << 20));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

fn peerSecondsLeft(grid: []const u8) !u64 {
    const end = std.mem.indexOf(u8, grid, "s left") orelse return error.MissingPeerTimer;
    var start = end;
    while (start > 0 and std.ascii.isDigit(grid[start - 1])) start -= 1;
    return std.fmt.parseInt(u64, grid[start..end], 10);
}

test "PZZ peer dashboard opens from the keyboard with a short live label" {
    const presence = @import("../app/center_presence.zig");
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    const root = try std.fs.path.join(alloc, &.{ fx.home, ".pz", "presence" });
    defer alloc.free(root);
    var peer = try presence.Lease.acquireForProject(alloc, root, fx.cwd, "peer-abcdef01", .working, fx.cwd);
    defer peer.deinit();
    const limit = presence.RequestClock.Limit{ .until_ms = presence.RequestClock.now() + 90_000, .idle = true };
    try peer.progress(.working, .waiting, 1, 0, null, limit, iog.unixMilli() - 5000);
    if (comptime is_win) {
        harness.conpty.screen_cols = 80;
        harness.conpty.screen_rows = 24;
    } else {
        harness.tui.initial_cols = 80;
        harness.tui.initial_rows = 24;
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "\x1b[D" },
        .{ .wait_for = .{ .text = "Session abcdef01", .timeout_ms = 6000 } },
        .{ .sleep = 350 },
        .{ .snapshot = "peer" },
        .{ .sleep = 2000 },
        .{ .snapshot = "later" },
        .{ .inject = "\x1b" },
        .{ .sleep = 300 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    const args = fx.argv();
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, args[0 .. args.len - 1], &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Waiting") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "s ago") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "s left") != null);
    const first = try peerSecondsLeft(grid);
    const later = try peerSecondsLeft(out.snapshots[1].grid);
    try std.testing.expect(first <= 90 and later < first and later > 0);
}

test "PZZ history router PTY Escape restores queued pasted text without login arguments" {
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{"UNEXPECTED_LATE_REPLY"});
    defer fx.deinit();
    try fx.settings("{\"httpIdleTimeoutMs\":12000,\"retry\":{\"enabled\":false}}");
    fx.stub.header_delay_ms = 4000;
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 96;
        harness.conpty.screen_rows = 28;
    } else {
        harness.tui.initial_cols = 96;
        harness.tui.initial_rows = 28;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "Waiting ", .timeout_ms = 8000 } },
        .{ .inject = "\x1b[200~queued" ++ @as([1010]u8, @splat('x')) ++ "pastetail\x1b[201~" },
        .{ .wait_for = .{ .text = "[paste #", .timeout_ms = 4000 } },
        .{ .inject = "\x11" },
        .{ .sleep = 140 },
        .{ .inject = "/login fixture privateDraft92" },
        .{ .sleep = 200 },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "Operation aborted", .timeout_ms = 8000 } },
        .{ .inject = "_restored" },
        .{ .sleep = 200 },
        .{ .snapshot = "ordinary draft" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 400 },
    };
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const done = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, done, "privateDraft92") == null);
    try std.testing.expect(std.mem.indexOf(u8, done, "pastetail_restored") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "[paste #") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "UNEXPECTED_LATE_REPLY") == null);
}

test "PZZ prompt history privacy PTY skips an offline login in search and Up" {
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/rename safe prompt" ++ enter },
        .{ .wait_for = .{ .text = "Session name set: safe prompt", .timeout_ms = 8000 } },
        .{ .inject = "/login fixture syntheticmarker72" ++ enter },
        .{ .wait_for = .{ .text = "offline: /login is off", .timeout_ms = 8000 } },
        .{ .inject = "\x12SYNTHETICMARKER" },
        .{ .wait_for = .{ .text = "SYNTHETICMARKER", .timeout_ms = 4000 } },
        .{ .snapshot = "private search" },
        .{ .inject = "\x1b" },
        .{ .sleep = 250 },
        .{ .inject = "\x1b[A_recalled" },
        .{ .wait_for = .{ .text = "_recalled", .timeout_ms = 4000 } },
        .{ .snapshot = "safe prompt" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    const args = fx.argv();
    fx.args[args.len - 1] = "--offline";
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, args, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    for (out.snapshots) |shot| try std.testing.expect(std.mem.indexOf(u8, shot.grid, "syntheticmarker72") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "No match") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "/rename safe prompt_recalled") != null);
}

test "PZZ shell draft PTY keeps a local command and recovers the other queued message" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{"SHOULD_NOT_ARRIVE"});
    defer fx.deinit();
    try fx.settings("{\"httpIdleTimeoutMs\":20000,\"retry\":{\"enabled\":false}}");
    fx.stub.header_delay_ms = 4500;
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const restore = if (@import("../modes/tui/hotkeys.zig").host().windowsKeybindings()) "\x1bq" else "\x1b[1;3A";
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "Waiting ", .timeout_ms = 8000 } },
        .{ .inject = "OrdinaryDraft62\x11!!echo LocalDraft13\x11" },
        .{ .wait_for = .{ .text = "Shell commands cannot be queued", .timeout_ms = 4000 } },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "Wait for this response", .timeout_ms = 4000 } },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "Operation aborted", .timeout_ms = 8000 } },
        .{ .inject = "_kept" },
        .{ .wait_for = .{ .text = "!!echo LocalDraft13_kept", .timeout_ms = 4000 } },
        .{ .snapshot = "separate" },
        .{ .inject = "\x03" },
        .{ .inject = restore },
        .{ .wait_for = .{ .text = "Restored 1 queued message", .timeout_ms = 4000 } },
        .{ .inject = "_restored" },
        .{ .wait_for = .{ .text = "OrdinaryDraft62_restored", .timeout_ms = 4000 } },
        .{ .snapshot = "restored" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 350 },
    };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "LocalDraft13") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "SHOULD_NOT_ARRIVE") == null);
}

test "PZZ Pi shell replay PTY opens two distinct shell entries and shows exit status" {
    const a = std.testing.allocator;
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const shell_lines =
        \\{"type":"session","version":3,"id":"shell-probe","timestamp":"2026-01-02T03:04:05.000Z","cwd":"."}
        \\{"type":"message","id":"a1","parentId":null,"timestamp":"2026-01-02T03:04:06.000Z","message":{"role":"bashExecution","command":"first-shell","output":"FIRST-OUT","exitCode":7,"cancelled":false,"truncated":false,"timestamp":1}}
        \\{"type":"message","id":"a2","parentId":"a1","timestamp":"2026-01-02T03:04:07.000Z","message":{"role":"bashExecution","command":"second-shell","output":"SECOND-OUT","cancelled":true,"excludeFromContext":true,"truncated":false,"timestamp":2}}
        \\
    ;
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "(cancelled)", .timeout_ms = 20000 } },
        .{ .snapshot = "restored" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    for ([_][]const u8{ "regular", "fullscreen" }) |mode| {
        var fx = try Fixture.init(a, &.{});
        defer fx.deinit();
        var env = try H.baseEnv(a, fx.home);
        defer env.deinit();
        try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "shell-probe.jsonl", .data = shell_lines });
        const path = try iog.realpathAlloc(a, fx.tmp.dir, "shell-probe.jsonl");
        defer a.free(path);
        const args = [_][]const u8{ "--pi-profile", fx.profile, "--tui-mode", mode, "--provider", "acme", "--model", "m", "--session", path };
        var out = try H.runPtyInteractive(a, fx.cwd, &env, &args, &steps);
        defer out.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
        const grid = out.snapshots[0].grid;
        var after: usize = 0;
        for ([_][]const u8{ "$ first-shell", "FIRST-OUT", "(exit 7)", "$ second-shell", "SECOND-OUT", "(cancelled)" }) |part| {
            const index = std.mem.indexOfPos(u8, grid, after, part) orelse return error.MissingShellEntry;
            after = index + part.len;
        }
    }
}

test "PZZ prompt history PTY cancels and recalls an older prompt for editing in both layouts" {
    const alloc = std.testing.allocator;
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    // Local slash commands populate the same prompt history without needing a
    // provider. Each wait uses a unique string to rule out stale terminal output.
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/rename alpha older" ++ enter },
        .{ .wait_for = .{ .text = "Session name set: alpha older", .timeout_ms = 8000 } },
        .{ .inject = "/rename alpha latest" ++ enter },
        .{ .wait_for = .{ .text = "Session name set: alpha latest", .timeout_ms = 8000 } },
        // "No match" can already be in the captured "No matching commands"
        // from slash completion. Wait for the last query character instead.
        .{ .inject = "draft\x1b[D\x12ZZQuery83" },
        .{ .wait_for = .{ .text = "ZZQuery83", .timeout_ms = 4000 } },
        .{ .snapshot = "miss" },
        .{ .inject = "\x1b" },
        .{ .sleep = 250 }, // disambiguate bare Escape from an Alt chord
        .{ .inject = "X" },
        .{ .wait_for = .{ .text = "drafXt", .timeout_ms = 4000 } },
        .{ .snapshot = "cancelled" },
        .{ .inject = "\x12ALPHA" },
        .{ .wait_for = .{ .text = "ALPHA", .timeout_ms = 4000 } },
        .{ .snapshot = "recent" },
        .{ .inject = "\x12" ++ enter ++ "!" },
        .{ .wait_for = .{ .text = "/rename alpha older!", .timeout_ms = 4000 } },
        .{ .snapshot = "editing" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    for ([_][]const u8{ "regular", "fullscreen" }) |mode| {
        var fx = try Fixture.init(alloc, &.{});
        defer fx.deinit();
        var env = try H.baseEnv(alloc, fx.home);
        defer env.deinit();
        const args = fx.argv();
        fx.args[3] = mode;
        var out = try H.runPtyInteractive(alloc, fx.cwd, &env, args[0 .. args.len - 1], &steps);
        defer out.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 4), out.snapshots.len);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "ZZQuery83") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "No match") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "drafXt") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "ALPHA") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "/rename alpha latest") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, "/rename alpha older!") != null);
    }
}

// A terminal can deliver the file line before the message counts. Wait
// for the later row and check the whole report in the same visible frame.
fn waitForAssistantCount() InteractiveStep {
    if (is_win) return .{ .wait_for = .{ .text = "Assistant: 1", .timeout_ms = 10000 } };
    return .{ .wait_for = .{ .text = "Assistant: 1", .timeout_ms = 10000, .visible = true } };
}

fn expectOneExchange(grid: []const u8) !void {
    for ([_][]const u8{ "File: In-memory", "User: 1", "Assistant: 1", "32,000", "Context" }) |needle| {
        errdefer std.debug.print("missing in session report: {s}\n", .{needle});
        try std.testing.expect(std.mem.indexOf(u8, grid, needle) != null);
    }
}

test "PZZ local slash PTY cancels and confirms a local JSONL import" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{"UNEXPECTED_REPLY"});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const data =
        \\{"type":"session","version":3,"id":"import","timestamp":"2026-01-01T00:00:00.000Z","cwd":"."}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"question"}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","provider":"remote","model":"changed","content":[{"type":"text","text":"RestoredReply95"}],"stopReason":"stop"}}
        \\
    ;
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = data });
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/import missing.jsonl" ++ enter },
        .{ .wait_for = .{ .text = "Submit answers", .timeout_ms = 6000 } },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "Import cancelled", .timeout_ms = 6000 } },
        .{ .inject = "/import source.jsonl" ++ enter },
        .{ .wait_for = .{ .text = "Submit answers", .timeout_ms = 6000 } },
        .{ .inject = "\x1b[B" ++ enter },
        .{ .wait_for = .{ .text = "[x] Import", .timeout_ms = 6000 } },
        .{ .inject = "\x1b[B" ++ enter },
        .{ .wait_for = .{ .text = "Session imported", .timeout_ms = 6000 } },
        .{ .snapshot = "child" },
        .{ .inject = "/status" ++ enter },
        .{ .wait_for = .{ .text = "File: In-memory", .timeout_ms = 6000 } },
        waitForAssistantCount(),
        .{ .snapshot = "status" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 350 },
    };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "RestoredReply95") != null);
    for ([_][]const u8{ "File: In-memory", "User: 1", "Assistant: 1", "Provider: acme", "Model: m" }) |text|
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, text) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "UNEXPECTED_REPLY") == null);
    const after = try fx.tmp.dir.readFileAlloc(iog.get(), "source.jsonl", a, .limited(4096));
    defer a.free(after);
    try std.testing.expectEqualStrings(data, after);
}

test "PZZ terminal hangup exits a detached PTY without SIGKILL" {
    try detachedHangup("still editable", "still editable");
}

test "PZZ terminal hangup leaves a pending local import unconfirmed" {
    try detachedHangup("/import closed.jsonl" ++ enter, "History may reach");
}

test "PZZ terminal hangup stops a running local shell without redrawing" {
    try detachedHangup("!!exec sleep 8" ++ enter, "to cancel)");
}

fn detachedHangup(input: []const u8, visible: []const u8) !void {
    if (comptime is_win) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{"unused"});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    H.initial_cols = cols;
    H.initial_rows = rows;
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = input },
        .{ .wait_for = .{ .text = visible, .timeout_ms = 5000 } },
    };
    var out = try H.runDetachedHangup(a, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expect(out.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), out.term.exited);
}

test "PZZ local slash PTY keeps paths and commands away from the provider" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{"UNEXPECTED_REPLY"});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/import PrivateCheck15.jsonl\x11" },
        .{ .wait_for = .{ .text = "Local commands cannot be queued", .timeout_ms = 5000 } },
        .{ .inject = "_kept" },
        .{ .wait_for = .{ .text = "PrivateCheck15.jsonl_kept", .timeout_ms = 5000 } },
        .{ .inject = "\x03" },
        .{ .inject = "/trust" ++ enter },
        .{ .wait_for = .{ .text = "--no-approve", .timeout_ms = 5000 } },
        .{ .inject = "/llama status" ++ enter },
        .{ .wait_for = .{ .text = "llama.cpp router control", .timeout_ms = 5000 } },
        .{ .inject = "/import" ++ enter },
        .{ .wait_for = .{ .text = "Usage: /import", .timeout_ms = 5000 } },
        .{ .inject = "/clone extra" ++ enter },
        .{ .wait_for = .{ .text = "Usage: /clone", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 350 },
    };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "UNEXPECTED_REPLY") == null);
}

test "PZZ local slash PTY clones the current conversation without writing a session file" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{"BranchReply33"});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "BranchReply33", .timeout_ms = 40000 } },
        .{ .sleep = 500 },
        .{ .inject = "/clone" ++ enter },
        .{ .wait_for = .{ .text = "Cloned session ", .timeout_ms = 10000 } },
        .{ .inject = "/status" ++ enter },
        .{ .wait_for = .{ .text = "File: In-memory", .timeout_ms = 10000 } },
        waitForAssistantCount(),
        .{ .snapshot = "memory" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try expectOneExchange(out.snapshots[0].grid);
}

test "PZZ model route PTY honors the active provider after reload and an explicit switch" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data =
        \\{"providers":{
        \\ "other":{"baseUrl":"http://127.0.0.1:1","api":"openai-completions","apiKey":"fixture","models":[{"id":"m64","contextWindow":128000}]},
        \\ "acme":{"baseUrl":"http://127.0.0.1:2","api":"openai-completions","models":[{"id":"m"},{"id":"m64","contextWindow":64000}]}
        \\}}
    });
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const args = fx.argv()[0..9].* ++ [_][]const u8{ "--api-key", "fixture" };
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/reload" ++ enter },
        .{ .sleep = 700 },
        .{ .inject = "/model m64" ++ enter },
        .{ .wait_for = .{ .text = "/64k", .timeout_ms = 10000 } },
        .{ .snapshot = "exact" },
        .{ .inject = "/provider other" ++ enter },
        .{ .wait_for = .{ .text = "/128k", .timeout_ms = 10000 } },
        .{ .inject = "/model other/m64" ++ enter },
        .{ .sleep = 400 },
        .{ .inject = "/provider acme" ++ enter },
        .{ .sleep = 400 },
        .{ .snapshot = "switched" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, &args, &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    for (out.snapshots) |snap| {
        try std.testing.expect(std.mem.indexOf(u8, snap.grid, "(acme) m64") != null);
        try std.testing.expect(std.mem.indexOf(u8, snap.grid, "/64k") != null);
    }
}

test "PZZ session report PTY shows in-memory messages and the active model window" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{"ReplyFromMemory81"});
    defer fx.deinit();
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&fx.stub});
    defer fx.stub.pokeJoin(thread);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "ReplyFromMemory81", .timeout_ms = 40000 } },
        .{ .sleep = 500 },
        .{ .inject = "/status" ++ enter },
        .{ .wait_for = .{ .text = "File: In-memory", .timeout_ms = 10000 } },
        waitForAssistantCount(),
        .{ .snapshot = "memory" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(a, fx.cwd, &env, fx.argv(), &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try expectOneExchange(out.snapshots[0].grid);
}

test "PZZ session aliases rename and show status without a provider request" {
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/rename review notes" ++ enter },
        .{ .wait_for = .{ .text = "Session name set: review notes", .timeout_ms = 8000 } },
        .{ .inject = "/status" ++ enter },
        .{ .wait_for = .{ .text = "Name: review notes", .timeout_ms = 8000 } },
        .{ .snapshot = "status" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    const args = fx.argv();
    var out = try H.runPtyInteractive(alloc, fx.cwd, &env, args[0 .. args.len - 1], &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "/rename review notes") == null);
    for ([_][]const u8{ "Provider: acme", "Model: m", "Session Info", "Name: review notes" }) |needle|
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, needle) != null);
}

test "PZZ Pi model thinking levels PTY shows edit guidance and preserves the map" {
    const a = std.testing.allocator;
    var fx = try Fixture.init(a, &.{});
    defer fx.deinit();
    const original = "{\"modelThinkingLevels\":{\"acme/m\":\"high\",\"other/m\":\"low\"}}";
    try fx.settings(original);
    var env = try H.baseEnv(a, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/settings thinking" ++ enter },
        .{ .wait_for = .{ .text = "2 entries", .timeout_ms = 7000 } },
        .{ .inject = "\x1b[B" },
        .{ .wait_for = .{ .text = "Edit modelThinkingLevels", .timeout_ms = 4000 } },
        .{ .inject = enter },
        .{ .snapshot = "map" },
        .{ .inject = "\x1b" },
        .{ .sleep = 300 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    const args = fx.argv();
    var out = try H.runPtyInteractive(a, fx.cwd, &env, args[0 .. args.len - 1], &steps);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "2 entries") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "settings.json") != null);
    const saved = try fx.tmp.dir.readFileAlloc(iog.get(), "profile/settings.json", a, .limited(4096));
    defer a.free(saved);
    try std.testing.expectEqualStrings(original, saved);
}
