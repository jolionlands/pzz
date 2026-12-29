//! Platform dispatch for the interactive (PTY) test harness.
//!
//! POSIX uses forkpty (src/test/pty_posix.zig); Windows uses a pipe pair
//! (src/test/pty_win.zig). Both spawn the real `pz` binary, inject
//! keystrokes and parse the ANSI stream with the same vscreen, so a UX row
//! can be proven with the same test on both platforms.
const builtin = @import("builtin");
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");

fn testPolicyKeyPair() !core.signing.KeyPair {
    const seed = try core.signing.Seed.parseHex("8052030376d47112be7f73ed7a019293dd12ad910b654455798b4667d73de166");
    return core.signing.KeyPair.fromSeed(seed);
}

pub fn writePolicy(dir: std.Io.Dir, doc: core.policy.Doc) !void {
    try dir.createDirPath(iog.get(), ".pz");
    const kp = try testPolicyKeyPair();
    const raw = try core.policy.encodeSignedDoc(std.testing.allocator, doc, kp);
    defer std.testing.allocator.free(raw);
    // Exercise the documented project path independently. Pulling the
    // application config into this executable duplicates its test graph.
    try dir.writeFile(iog.get(), .{ .sub_path = ".pz/policy.json", .data = raw });
}

const impl = if (builtin.os.tag == .windows)
    @import("pty_win.zig")
else
    @import("pty_posix.zig");

pub const InteractiveStep = impl.InteractiveStep;
pub const InteractiveOut = impl.InteractiveOut;
pub const PtyScreen = impl.PtyScreen;
pub const runPtyInteractive = impl.runPtyInteractive;
pub const baseEnv = impl.baseEnv;

/// Real-console (ConPTY) runner, Windows only. Same API as `impl`.
pub const conpty = if (builtin.os.tag == .windows) @import("pty_conpty.zig") else struct {};

/// The harness for the tests that drive the Pi-profile TUI.
///
/// The Pi TUI needs a terminal on both ends: P-55 (pi's `resolveAppMode`)
/// runs a Pi-profile child in print mode when its stdin or its stdout is not
/// a terminal, and a print-mode run draws no TUI at all. The Windows pipe
/// pair is not a terminal, so the pipe harness cannot reach the Pi TUI: the
/// Pi TUI tests drive the ConPTY harness there, which hands the child genuine
/// console handles. POSIX keeps the forkpty harness, whose pty is a terminal
/// on both ends.
pub const tui = if (builtin.os.tag == .windows) @import("pty_conpty.zig") else impl;
