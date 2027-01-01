//! Root for the real-binary PTY integration tests.
//!
//! These fork and exec the actual `pz` binary and drive it through a
//! terminal, so they get their own test process: collected into the unit
//! suite's process they were order dependent (the same test passed alone and
//! lost its first frame when any other test had run before it — see
//! HANDOFF-20261101.md, A1).
//!
//! `zig build test` runs this root and `src/tests.zig` as two processes.
//!
//! A test binary holds the test blocks of every file of its module that the
//! compilation reaches through an `@import` by path, not only the files this
//! root names: a file that one of these tests imports brings its own tests
//! into this binary (`pty_mcp_lazy_test.zig` brought those of
//! `core/mcp/config.zig` and `core/mcp/trust.zig`). An import in code that
//! nothing references does not count, and a file of another module
//! (`@import("iog")`) keeps its tests. The platform file is named here so its
//! walkthroughs are in this binary whatever the other files reference.
const builtin = @import("builtin");

comptime {
    if (builtin.os.tag == .windows) {
        _ = @import("test/pty_win.zig");
    } else {
        _ = @import("test/pty_posix.zig");
    }
    _ = @import("test/pty_stream_test.zig");
    // MEM-PTY samples the real chat via procfs or the ConPTY child handle.
    if (builtin.os.tag == .linux or builtin.os.tag == .windows) _ = @import("test/pty_memory_test.zig");
    // IR-1: the Pi-profile regular-mode (inline) renderer over a real terminal.
    _ = @import("test/pty_inline_test.zig");
    // IR-4: selectors and the slash menu in the document, in the editor slot.
    _ = @import("test/pty_inline_selector_test.zig");
    // RESUME-PTY: /resume on a large session folder draws its first frame at
    // once and reads the folder in slices (the owner's freeze, 2026-12-05).
    _ = @import("test/pty_resume_load_test.zig");
    // UXF-F: the footer names the provider, the thinking level and the model
    // cycle, read off the screen after each key.
    _ = @import("test/pty_footer_cycle_test.zig");
    // IR-5: the cursor and the editor in the document: pi's fake cursor,
    // the hidden hardware cursor and `PI_HARDWARE_CURSOR=1`.
    _ = @import("test/pty_inline_cursor_test.zig");
    // IR8-WIN: the Windows sign-off checklist of the inline renderer, driven
    // through a ConPTY on the Windows host.
    _ = @import("test/pty_ir8_win_test.zig");
    // IR8-HOST: plan §7 item 8 — the same items 1-7 with a shell as pz's
    // parent (pwsh 7, Windows PowerShell 5.1, cmd.exe) and under the legacy
    // conhost, whose screen buffer is read through a helper process.
    _ = @import("test/pty_ir8_host_test.zig");
    // UX-41/UX-28: `/login` shows pi's authentication-method menu and Esc
    // closes it; `/logout` prints pi's status text.
    _ = @import("test/pty_ux_r2_login_test.zig");
    // JUICE-B: the owner's juice pass for the tool, code and diff blocks
    // (UXJ-3, UXJ-8, UXJ-11), driven through a real terminal.
    _ = @import("test/pty_ux_juice_b_test.zig");
    // A comment of the /readfiles viewer becomes a draft and then a message.
    _ = @import("test/pty_files_comment_test.zig");
    // The notification at the end of a turn and at a question.
    _ = @import("test/pty_turn_notify_test.zig");

    // UXJ-10 (P-10): the exit screen says the session was saved, with its
    // message count.
    _ = @import("test/pty_uxj_exit_test.zig");
    // UXJ-13/UXJ-14: the MCP servers connect in the background, so the first
    // frame is drawn before any of them answers, and one dim status row says
    // what they are doing.
    _ = @import("test/pty_uxj13_test.zig");
    _ = @import("test/pty_uxj14_test.zig");
    // Plan batch 3: twelve configured MCP servers start none of them until a tool is used.
    _ = @import("test/pty_mcp_lazy_test.zig");
    _ = @import("test/pty_mcp_approval_test.zig");
    // PZZ-22: a permission mode asks in the terminal, one question at a time.
    _ = @import("test/pty_permission_mode_test.zig");
    // CM10-WIN: the Windows sign-off checklist of the codemode row, driven
    // through a ConPTY on the Windows host. Its tests are ConPTY-only (the
    // `conpty` module does not exist on POSIX), so the file is imported only
    // on Windows: importing it unconditionally broke the POSIX test binary's
    // compile even though every test would have skipped.
    if (builtin.os.tag == .windows) {
        _ = @import("test/pty_cm10_win_test.zig");
        // JUICE-A: the juice pass's progress and status items (UXJ-1, UXJ-9,
        // UXJ-12), driven through a ConPTY. ConPTY-only, like CM10-WIN: the
        // `conpty` module does not exist on POSIX.
        _ = @import("test/pty_juice_a_test.zig");
        // JUICE2-CTX: the status row's context meter (UXJ-16) in both modes and
        // both layouts. ConPTY-only, like the other juice passes.
        _ = @import("test/pty_juice2_ctx_test.zig");
        // JUICE2-MODEL: the richer `/model` picker (UXJ-15), driven through a
        // ConPTY like JUICE-A.
        _ = @import("test/pty_uxj2_model_test.zig");
        // JUICE2-THINK: the thinking block's live timer and its folded
        // finished form (UXJ-17, UXJ-18), driven through a ConPTY.
        _ = @import("test/pty_juice_think_test.zig");
    }
}
