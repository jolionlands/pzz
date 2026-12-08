//! IR8-HOST: plan §7 item 8 — the same seven checklist items repeated with a
//! **different parent process** for pz.
//!
//! Item 8 of the Windows sign-off says: "Repeat 1-7 in `cmd.exe` under conhost
//! (informational), and under `pwsh` inside Windows Terminal." Both halves are
//! automatable:
//!
//!   * **Windows Terminal's console host is the ConPTY engine** the harness
//!     already drives. What changes with a shell is the parent process, so the
//!     three shell hosts below run pz as the child of PowerShell 7,
//!     Windows PowerShell 5.1 and `cmd.exe` inside the same pseudo console.
//!     Each command line ends with the shell's own output
//!     (`; Write-Output AFTER-PZ` / `& echo AFTER-PZ`), and item 7 then checks
//!     that it landed on the row **under pz's resume hint**: a shell that was
//!     left with the wrong console modes or the wrong cursor would not.
//!   * **The legacy conhost** is a different host: there is no VT stream to
//!     read. The test starts `conhost.exe cmd.exe …` (launching `conhost.exe`
//!     directly keeps Windows from handing the window to another default
//!     terminal) and reads that console's screen buffer from a helper process
//!     (`src/test/conhost_helper.zig`) with `FreeConsole` +
//!     `AttachConsole(<pid of cmd.exe>)` + `CONOUT$` /
//!     `ReadConsoleOutputCharacterW`, and types with `CONIN$` /
//!     `WriteConsoleInputW`. The **test runner never touches its own stdio**:
//!     every attach happens in the helper, which exits at once.
//!
//! The script and the assertions are those of `IR8-WIN 1` … `IR8-WIN 7`, from
//! `src/test/ir8_host_kit.zig`: nothing is copied, only the launcher is
//! parameterised. What each host can show differs and the plan (§7.1) records
//! it: the legacy conhost has no byte stream (so there is no `ESC[3J` count
//! there) but it does keep its scrollback in the screen buffer, which is
//! *better* evidence for items 1 and 2 than a frame-based host can give.
//!
//! A real pz bug would not be hidden by any of this: every check is the same
//! one the ConPTY rows make, and a host that shows something else fails.
const std = @import("std");
const ir8 = @import("ir8_host_kit.zig");

const is_win = ir8.is_win;

// ── PowerShell 7 (`C:\pz\pwsh7\pwsh.exe`, or `PZ_TEST_PWSH`) ─────────────────
//
// Skips **by name** on a machine without the portable install, never silently:
// `IR8-HOST pwsh7: <path> does not exist; set PZ_TEST_PWSH to a PowerShell 7`.

test "IR8-HOST pwsh7 1: no alternate screen and no mouse tracking" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh7, .item1);
}

test "IR8-HOST pwsh7 2: a 150-line reply is written once and scrolls" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh7, .item2);
}

test "IR8-HOST pwsh7 3: streaming rewrites no chat row" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh7, .item3);
}

test "IR8-HOST pwsh7 4: a narrower and a wider resize keep the history" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh7, .item4);
}

test "IR8-HOST pwsh7 5: /settings, /model and /resume open in the editor slot" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh7, .item5);
}

test "IR8-HOST pwsh7 6: / opens the menu under the editor" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh7, .item6);
}

test "IR8-HOST pwsh7 7: Ctrl+C twice prints the hint and the shell's output follows it" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh7, .item7);
}

// ── Windows PowerShell 5.1 (`%SystemRoot%\System32\WindowsPowerShell\v1.0`) ──

test "IR8-HOST pwsh5 1: no alternate screen and no mouse tracking" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh5, .item1);
}

test "IR8-HOST pwsh5 2: a 150-line reply is written once and scrolls" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh5, .item2);
}

test "IR8-HOST pwsh5 3: streaming rewrites no chat row" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh5, .item3);
}

test "IR8-HOST pwsh5 4: a narrower and a wider resize keep the history" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh5, .item4);
}

test "IR8-HOST pwsh5 5: /settings, /model and /resume open in the editor slot" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh5, .item5);
}

test "IR8-HOST pwsh5 6: / opens the menu under the editor" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh5, .item6);
}

test "IR8-HOST pwsh5 7: Ctrl+C twice prints the hint and the shell's output follows it" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.pwsh5, .item7);
}

// ── cmd.exe as pz's parent inside the pseudo console ─────────────────────────

test "IR8-HOST cmd 1: no alternate screen and no mouse tracking" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.cmd, .item1);
}

test "IR8-HOST cmd 2: a 150-line reply is written once and scrolls" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.cmd, .item2);
}

test "IR8-HOST cmd 3: streaming rewrites no chat row" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.cmd, .item3);
}

test "IR8-HOST cmd 4: a narrower and a wider resize keep the history" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.cmd, .item4);
}

test "IR8-HOST cmd 5: /settings, /model and /resume open in the editor slot" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.cmd, .item5);
}

test "IR8-HOST cmd 6: / opens the menu under the editor" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.cmd, .item6);
}

test "IR8-HOST cmd 7: Ctrl+C twice prints the hint and the shell's output follows it" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.cmd, .item7);
}

// ── cmd.exe under the legacy conhost (read from its screen buffer) ───────────
//
// Item 7 is the row this host was missing: on the legacy console pz restored
// the console's output mode (VT processing off, `outmode=0x3`) before its last
// writes left the writer, so the shutdown bytes and the `To resume this
// session:` hint were stored as literal text (`←[2m` … under CP437), the
// editor box and footer of the final frame never reached the screen, and
// `AFTER-PZ` landed on pz's footer row. The row is back and it is the red test
// of lane CONHOST-EXIT (plan §7.1).

test "IR8-HOST conhost 1: no alternate screen and no mouse tracking" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.conhost_cmd, .item1);
}

test "IR8-HOST conhost 2: a 150-line reply is written once and scrolls" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.conhost_cmd, .item2);
}

test "IR8-HOST conhost 3: streaming rewrites no chat row" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.conhost_cmd, .item3);
}

test "IR8-HOST conhost 4: a narrower and a wider resize keep the history" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.conhost_cmd, .item4);
}

test "IR8-HOST conhost 5: /settings, /model and /resume open in the editor slot" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.conhost_cmd, .item5);
}

test "IR8-HOST conhost 6: / opens the menu under the editor" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.conhost_cmd, .item6);
}

test "IR8-HOST conhost 7: Ctrl+C twice prints the hint and the shell's output follows it" {
    if (comptime !is_win) return error.SkipZigTest;
    try ir8.hostItem(.conhost_cmd, .item7);
}
