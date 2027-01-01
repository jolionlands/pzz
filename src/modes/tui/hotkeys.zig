//! The advertised key bindings.
//!
//! The hotkeys screen combines this table with the active composer shortcuts.
//! Each table entry carries the exact bytes that must trigger it. A test in
//! input.zig drives the decoder with those bytes.
//!
//! The table has two kinds of entry:
//!
//!   * the app actions of the keybinding registry (src/core/keybindings.zig).
//!     Their chord is not written down here: the registry decides which
//!     chord an action uses on this host, and this table only says how the
//!     chord is produced. That is what makes the screen honest on Windows
//!     Terminal, where Shift+Ctrl+P cannot be produced but Alt+P can
//!     (KEY-01, KEY-09).
//!   * the editor keys, which are the same on every host.
//!
//! An entry is only advertised when the host can really produce it: the
//! Kitty-only entries need a terminal that speaks the Kitty keyboard
//! protocol, and the terminal-owned chords (Ctrl+V on Windows Terminal) are
//! only shown where the terminal does not take them.
const std = @import("std");
const builtin = @import("builtin");
const editor = @import("editor.zig");
const keybindings = @import("../../core/keybindings.zig");
/// P23 part B: the `pi-web-access` shortcuts, advertised only while the
/// package's extension is loaded (Pi lists an extension shortcut only then).
const web_access_cmds = @import("../../app/web_access_cmds.zig");

/// What the input decoder must produce for the binding bytes.
pub const Expect = union(enum) {
    key: editor.Key,
    /// Ctrl+P: the decoder reports it as its own event, not as a key.
    model_next: void,
    /// Alt+P / Shift+Ctrl+P: the decoder reports it as its own event.
    model_prev: void,
    /// A lone ESC: the reader delivers it as the ESC key once no further
    /// input follows.
    lone_esc: void,
};

/// One binding the screen may show.
pub const Entry = struct {
    /// The app action, or null for an editor-only key.
    id: ?keybindings.Id = null,
    /// The chord that triggers the binding. Null for an editor-only key.
    chord: ?keybindings.Chord = null,
    /// What the screen shows, e.g. "Ctrl+W". Null: derived from the chord.
    keys: ?[]const u8 = null,
    /// What the binding does.
    action: []const u8,
    /// The exact bytes that must trigger the binding.
    bytes: []const u8,
    /// What the decoder must produce for those bytes.
    expect: Expect,
    /// Terminal caveat, shown next to the binding when set.
    note: []const u8 = "",
    /// The binding needs a terminal that speaks the Kitty keyboard protocol.
    kitty_only: bool = false,
    /// The binding does not survive the ConPTY key mapping.
    conpty_unreliable: bool = false,
    /// The binding is only bound where the terminal does not take Ctrl+V.
    posix_only: bool = false,
    /// The binding is only bound on Windows and WSL.
    windows_only: bool = false,
    /// The binding belongs to the `pi-web-access` package (P23 part B): an
    /// extension's shortcut exists only while its extension is loaded, so the
    /// row is listed only when the run publishes the package.
    web: bool = false,
    /// The binding scrolls a transcript viewport: Pi's alt-screen viewport,
    /// where `tui.altScreen.*` and the wheel scroll the transcript. A host
    /// with no viewport does not have the binding at all (plan section 1.10,
    /// IR-3: Pi's regular mode leaves the wheel to the terminal and binds no
    /// `tui.altScreen.*` key).
    viewport_only: bool = false,
    /// What the binding does when there is no viewport. The row stays
    /// advertised with this action, because the key is still bound: in Pi's
    /// regular mode PageUp/PageDown page the editor cursor
    /// (`tui.editor.pageUp`, editor.js:1643-1654).
    action_without_viewport: ?[]const u8 = null,
};

/// The bindings, in screen order. The entries of an app action are listed
/// for every chord the action can use; the screen shows the one the
/// registry picked for this host.
pub const entries = [_]Entry{
    .{ .keys = "Enter", .action = "Submit message (steer while running)", .bytes = "\r", .expect = .{ .key = .enter } },
    .{ .keys = "ESC", .action = "Clear input / Cancel", .bytes = "\x1b", .expect = .lone_esc },
    .{ .keys = "Ctrl+C", .action = "Clear input / Quit", .bytes = "\x03", .expect = .{ .key = .ctrl_c } },
    .{ .keys = "Ctrl+D", .action = "Quit (when input empty)", .bytes = "\x04", .expect = .{ .key = .ctrl_d } },
    .{
        .id = .editor_undo,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'z' } },
        .action = "Undo",
        .bytes = "\x1a",
        .expect = .{ .key = .ctrl_z },
    },
    .{
        .id = .editor_undo,
        .chord = keybindings.Chord{ .alt = true, .base = .{ .char = 'z' } },
        .action = "Undo",
        .bytes = "\x1bz",
        .expect = .{ .key = .alt_z },
    },
    .{
        .keys = "Ctrl+Shift+Z",
        .action = "Redo",
        .bytes = "\x1b[122;6u",
        .expect = .{ .key = .ctrl_shift_z },
        .kitty_only = true,
        .note = "needs a Kitty-protocol terminal",
    },
    // P23 part B: the two shortcuts of the owner's `pi-web-access` 0.33.0
    // package (`index.ts:254`, `:1783-1812`). Its descriptions are the
    // package's; the chords are `DEFAULT_SHORTCUTS` and may be rebound with
    // `shortcuts.curate` / `shortcuts.activity` in `web-search.json`, so the
    // rows are the defaults.
    .{
        .keys = "Ctrl+Shift+S",
        .action = "Review search results",
        .bytes = "\x1b[115;6u",
        .expect = .{ .key = .ctrl_shift_s },
        .kitty_only = true,
        .note = "needs a Kitty-protocol terminal",
        .web = true,
    },
    .{
        .keys = "Ctrl+Shift+W",
        .action = "Toggle web search activity",
        .bytes = "\x1b[119;6u",
        .expect = .{ .key = .ctrl_shift_w },
        .kitty_only = true,
        .note = "needs a Kitty-protocol terminal",
        .web = true,
    },
    .{ .keys = "Up/Down", .action = "Input history", .bytes = "\x1b[A", .expect = .{ .key = .up } },
    .{ .keys = "Ctrl+R", .action = "Search prompt history", .bytes = "\x12", .expect = .{ .key = .ctrl_r } },
    .{ .keys = "Left", .action = "Command center (empty editor)", .bytes = "\x1b[D", .expect = .{ .key = .left } },
    .{ .keys = "Ctrl+A", .action = "Move to start", .bytes = "\x01", .expect = .{ .key = .ctrl_a } },
    .{ .keys = "Ctrl+E", .action = "Move to end", .bytes = "\x05", .expect = .{ .key = .ctrl_e } },
    .{ .keys = "Ctrl+J", .action = "Insert newline", .bytes = "\x0a", .expect = .{ .key = .ctrl_j } },
    .{ .keys = "Ctrl+K", .action = "Delete to end of line", .bytes = "\x0b", .expect = .{ .key = .ctrl_k } },
    .{ .keys = "Ctrl+U", .action = "Delete whole line", .bytes = "\x15", .expect = .{ .key = .ctrl_u } },
    .{ .keys = "Ctrl+W", .action = "Delete word backward", .bytes = "\x17", .expect = .{ .key = .ctrl_w } },
    .{ .keys = "Alt+D", .action = "Delete word forward", .bytes = "\x1bd", .expect = .{ .key = .alt_d } },
    .{ .keys = "Ctrl+Y", .action = "Yank (paste from kill ring)", .bytes = "\x19", .expect = .{ .key = .ctrl_y } },
    .{ .keys = "Alt+Y", .action = "Yank-pop (cycle kill ring)", .bytes = "\x1by", .expect = .{ .key = .alt_y } },
    .{ .keys = "Ctrl+]", .action = "Jump to character", .bytes = "\x1d", .expect = .{ .key = .ctrl_close_bracket } },
    .{ .keys = "Alt+B", .action = "Move word left", .bytes = "\x1bb", .expect = .{ .key = .alt_b } },
    .{ .keys = "Ctrl+Left", .action = "Move word left", .bytes = "\x1b[1;5D", .expect = .{ .key = .ctrl_left } },
    .{ .keys = "Alt+F", .action = "Move word right", .bytes = "\x1bf", .expect = .{ .key = .alt_f } },
    .{ .keys = "Ctrl+Right", .action = "Move word right", .bytes = "\x1b[1;5C", .expect = .{ .key = .ctrl_right } },
    .{
        .id = .thinking_cycle,
        .chord = keybindings.Chord{ .shift = true, .base = .tab },
        .action = "Cycle thinking level",
        .bytes = "\x1b[Z",
        .expect = .{ .key = .shift_tab },
    },
    .{
        .id = .permission_cycle,
        .chord = keybindings.Chord{ .alt = true, .base = .{ .char = 'a' } },
        .action = "Cycle permission mode",
        .bytes = "\x1ba",
        .expect = .{ .key = .alt_a },
    },
    .{
        .id = .model_cycle_forward,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'p' } },
        .action = "Cycle model",
        .bytes = "\x10",
        .expect = .model_next,
    },
    .{
        .id = .plan_toggle,
        .chord = keybindings.Chord{ .ctrl = true, .alt = true, .base = .{ .char = 'p' } },
        .action = "Toggle Plan mode",
        .bytes = "\x1b\x10",
        .expect = .{ .key = .ctrl_alt_p },
    },
    .{
        .id = .model_cycle_backward,
        .chord = keybindings.Chord{ .alt = true, .base = .{ .char = 'p' } },
        .action = "Reverse cycle model",
        .bytes = "\x1bp",
        .expect = .model_prev,
        .note = "Windows Terminal cannot report shift+ctrl+p",
    },
    .{
        .id = .model_cycle_backward,
        .chord = keybindings.Chord{ .ctrl = true, .shift = true, .base = .{ .char = 'p' } },
        .action = "Reverse cycle model",
        .bytes = "\x1b[1;6P",
        .expect = .model_prev,
    },
    .{
        .id = .model_select,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'l' } },
        .action = "Select model",
        .bytes = "\x0c",
        .expect = .{ .key = .ctrl_l },
    },
    .{
        .id = .tools_expand,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'o' } },
        .action = "Toggle tool output",
        .bytes = "\x0f",
        .expect = .{ .key = .ctrl_o },
    },
    .{
        .id = .thinking_toggle,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 't' } },
        .action = "Toggle thinking blocks",
        .bytes = "\x14",
        .expect = .{ .key = .ctrl_t },
    },
    .{
        .id = .editor_external,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'g' } },
        .action = "External editor",
        .bytes = "\x07",
        .expect = .{ .key = .ctrl_g },
    },
    .{
        .id = .message_copy,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'x' } },
        .action = "Copy message to clipboard",
        .bytes = "\x18",
        .expect = .{ .key = .ctrl_x },
    },
    .{
        .id = .clipboard_paste_image,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'v' } },
        .action = "Paste image",
        .bytes = "\x16",
        .expect = .{ .key = .ctrl_v },
        .posix_only = true,
    },
    .{
        .id = .clipboard_paste_image,
        .chord = keybindings.Chord{ .alt = true, .base = .{ .char = 'v' } },
        .action = "Paste image",
        .bytes = "\x1bv",
        .expect = .{ .key = .alt_v },
        .windows_only = true,
        .note = "the terminal takes ctrl+v for its own paste",
    },
    .{
        .id = .message_follow_up,
        .chord = keybindings.Chord{ .alt = true, .base = .enter },
        .action = "Queue follow-up message",
        .bytes = "\x1b\r",
        .expect = .{ .key = .alt_enter },
        .posix_only = true,
        .note = "unreliable under ConPTY",
    },
    .{
        .id = .message_follow_up,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'q' } },
        .action = "Queue follow-up message",
        .bytes = "\x11",
        .expect = .{ .key = .ctrl_q },
        .windows_only = true,
    },
    .{
        .id = .message_dequeue,
        .chord = keybindings.Chord{ .alt = true, .base = .up },
        .action = "Restore queued messages to editor",
        .bytes = "\x1b[1;3A",
        .expect = .{ .key = .alt_up },
        .posix_only = true,
    },
    .{
        .id = .message_dequeue,
        .chord = keybindings.Chord{ .alt = true, .base = .{ .char = 'q' } },
        .action = "Restore queued messages to editor",
        .bytes = "\x1bq",
        .expect = .{ .key = .alt_q },
        .windows_only = true,
    },
    .{
        .id = .alt_screen_previous_prompt,
        .chord = keybindings.Chord{ .ctrl = true, .base = .up },
        .action = "Previous prompt",
        .bytes = "\x1b[1;5A",
        .expect = .{ .key = .ctrl_up },
        .windows_only = true,
        .viewport_only = true,
    },
    .{
        .id = .alt_screen_previous_prompt,
        .chord = keybindings.Chord{ .ctrl = true, .shift = true, .base = .up },
        .action = "Previous prompt",
        .bytes = "\x1b[1;6A",
        .expect = .{ .key = .ctrl_shift_up },
        .posix_only = true,
        .viewport_only = true,
    },
    .{
        .id = .alt_screen_next_prompt,
        .chord = keybindings.Chord{ .ctrl = true, .base = .down },
        .action = "Next prompt",
        .bytes = "\x1b[1;5B",
        .expect = .{ .key = .ctrl_down },
        .windows_only = true,
        .viewport_only = true,
    },
    .{
        .id = .alt_screen_next_prompt,
        .chord = keybindings.Chord{ .ctrl = true, .shift = true, .base = .down },
        .action = "Next prompt",
        .bytes = "\x1b[1;6B",
        .expect = .{ .key = .ctrl_shift_down },
        .posix_only = true,
        .viewport_only = true,
    },
    .{
        .id = .alt_screen_search,
        .chord = keybindings.Chord{ .ctrl = true, .base = .{ .char = 'f' } },
        .action = "Search the transcript",
        .bytes = "\x06",
        .expect = .{ .key = .ctrl_f },
        .windows_only = true,
        .viewport_only = true,
    },
    .{
        .id = .alt_screen_search,
        .chord = keybindings.Chord{ .ctrl = true, .shift = true, .base = .{ .char = 'f' } },
        .action = "Search the transcript",
        .bytes = "\x1b[70;6u",
        .expect = .{ .key = .ctrl_shift_f },
        .posix_only = true,
        .kitty_only = true,
        .note = "needs a Kitty-protocol terminal",
        .viewport_only = true,
    },
    .{
        .keys = "Page Up/Down",
        .action = "Scroll transcript (half page)",
        // Pi binds PageUp/PageDown to the editor wherever the transcript has
        // no viewport: they move the cursor by a page (IR-3).
        .action_without_viewport = "Scroll by page",
        .bytes = "\x1b[5~",
        .expect = .{ .key = .page_up },
    },
};

/// The host this program runs on. Re-exported so the callers of the startup
/// panel do not have to reach into the keybinding registry.
pub const Host = keybindings.Host;

/// One decoder case: the bytes the terminal sends and the event the input
/// decoder must produce for them.
pub const Case = struct {
    bytes: []const u8,
    expect: Expect,
};

/// One row of the startup hotkeys panel.
///
/// The startup panel is the first thing the user sees, so a row it prints
/// must name something the input decoder can really produce. A row carries
/// the bytes of its binding, and a test drives the decoder with them, so a
/// row that cannot fire cannot be printed (KEY-09, S2-28).
pub const StartupRow = struct {
    /// The key text the panel shows. Null when the host decides the text.
    keys: ?[]const u8 = null,
    /// The registry actions the row shows, when the host decides the text.
    /// The panel prints the canonical chord of each, joined with "/".
    ids: []const keybindings.Id = &[_]keybindings.Id{},
    /// What the row does.
    action: []const u8,
    /// The decoder cases that prove the row can fire.
    cases: []const Case = &[_]Case{},
};

/// The rows of the startup hotkeys panel, in screen order.
///
/// The panel is the port of pi's startup header
/// (pi: src/modes/interactive/interactive-mode.ts:657-677). The rows that
/// name an action come from the keybinding registry, so the panel shows the
/// chord the host can really produce. The rows that name a literal key carry
/// the bytes the decoder must see.
pub const startup_rows = [_]StartupRow{
    .{
        .keys = "escape",
        .action = "to interrupt",
        .cases = &.{.{ .bytes = "\x1b", .expect = .lone_esc }},
    },
    .{
        .keys = "ctrl+c",
        .action = "to clear",
        .cases = &.{.{ .bytes = "\x03", .expect = .{ .key = .ctrl_c } }},
    },
    .{
        .keys = "ctrl+c twice",
        .action = "to exit",
        .cases = &.{.{ .bytes = "\x03", .expect = .{ .key = .ctrl_c } }},
    },
    .{
        .keys = "ctrl+d",
        .action = "to exit (empty)",
        .cases = &.{.{ .bytes = "\x04", .expect = .{ .key = .ctrl_d } }},
    },
    .{
        .keys = "ctrl+z",
        .action = "to undo",
        .cases = &.{.{ .bytes = "\x1a", .expect = .{ .key = .ctrl_z } }},
    },
    .{
        .keys = "up/down",
        .action = "for input history",
        .cases = &.{
            .{ .bytes = "\x1b[A", .expect = .{ .key = .up } },
            .{ .bytes = "\x1b[B", .expect = .{ .key = .down } },
        },
    },
    .{
        .keys = "ctrl+a/e",
        .action = "to start/end of line",
        .cases = &.{
            .{ .bytes = "\x01", .expect = .{ .key = .ctrl_a } },
            .{ .bytes = "\x05", .expect = .{ .key = .ctrl_e } },
        },
    },
    .{
        .keys = "ctrl+j",
        .action = "to insert newline",
        .cases = &.{.{ .bytes = "\x0a", .expect = .{ .key = .ctrl_j } }},
    },
    .{
        .keys = "ctrl+k/u",
        .action = "to delete to end/all",
        .cases = &.{
            .{ .bytes = "\x0b", .expect = .{ .key = .ctrl_k } },
            .{ .bytes = "\x15", .expect = .{ .key = .ctrl_u } },
        },
    },
    .{
        .keys = "ctrl+w",
        .action = "to delete word",
        .cases = &.{.{ .bytes = "\x17", .expect = .{ .key = .ctrl_w } }},
    },
    .{
        .keys = "alt+b/f",
        .action = "to move by word",
        .cases = &.{
            .{ .bytes = "\x1bb", .expect = .{ .key = .alt_b } },
            .{ .bytes = "\x1bf", .expect = .{ .key = .alt_f } },
        },
    },
    .{
        .ids = &.{keybindings.Id.thinking_cycle},
        .action = "to cycle thinking level",
    },
    .{
        .ids = &.{ keybindings.Id.model_cycle_forward, keybindings.Id.model_cycle_backward },
        .action = "to cycle models",
    },
    .{
        .ids = &.{keybindings.Id.model_select},
        .action = "to select model",
    },
    .{
        .ids = &.{keybindings.Id.tools_expand},
        .action = "to expand tools",
    },
    .{
        .ids = &.{keybindings.Id.thinking_toggle},
        .action = "to expand thinking",
    },
    .{
        .ids = &.{keybindings.Id.editor_external},
        .action = "for external editor",
    },
    .{
        .keys = "/",
        .action = "for commands",
        .cases = &.{.{ .bytes = "/", .expect = .{ .key = .{ .char = '/' } } }},
    },
    .{
        .keys = "!",
        .action = "to run bash",
        .cases = &.{.{ .bytes = "!", .expect = .{ .key = .{ .char = '!' } } }},
    },
    .{
        .keys = "!!",
        .action = "to run bash (no context)",
        .cases = &.{.{ .bytes = "!", .expect = .{ .key = .{ .char = '!' } } }},
    },
    .{
        .ids = &.{keybindings.Id.message_follow_up},
        .action = "to queue follow-up",
    },
    .{
        .ids = &.{keybindings.Id.message_dequeue},
        .action = "to restore queued messages",
    },
    .{
        .ids = &.{keybindings.Id.clipboard_paste_image},
        .action = "to paste image",
    },
    .{
        // pz cannot attach a dropped file: the input decoder has no drop
        // protocol, so the panel must not promise one. The file a message
        // names with @path is inlined, or attached as an image part
        // (src/app/file_args.zig).
        .keys = "@path",
        .action = "to attach a file",
        .cases = &.{.{ .bytes = "@", .expect = .{ .key = .{ .char = '@' } } }},
    },
};

/// The hints of the compact startup header, in pi's order.
///
/// pi's startup header is one line of condensed hints, not a table of every
/// binding (pi: src/modes/interactive/interactive-mode.ts:751-757,
/// `compactInstructions`). pz shows the same five hints, in the same order,
/// with the chords the keybinding registry picks for this host. The rows
/// carry the decoder cases, so a hint cannot name a key the decoder does
/// not know (KEY-09).
pub const compact_hints = [_]StartupRow{
    .{
        .keys = "escape",
        .action = "interrupt",
        .cases = &.{.{ .bytes = "\x1b", .expect = .lone_esc }},
    },
    .{
        .keys = "ctrl+c/ctrl+d",
        .action = "clear/exit",
        .cases = &.{
            .{ .bytes = "\x03", .expect = .{ .key = .ctrl_c } },
            .{ .bytes = "\x04", .expect = .{ .key = .ctrl_d } },
        },
    },
    .{
        .keys = "/",
        .action = "commands",
        .cases = &.{.{ .bytes = "/", .expect = .{ .key = .{ .char = '/' } } }},
    },
    .{
        .keys = "!",
        .action = "bash",
        .cases = &.{.{ .bytes = "!", .expect = .{ .key = .{ .char = '!' } } }},
    },
    .{
        .ids = &.{keybindings.Id.tools_expand},
        .action = "more",
    },
};

/// The key text a startup row shows on this host.
///
/// A row with a literal key text shows it; a row that names registry actions
/// shows the canonical chord of each, joined with "/".
pub fn startupRowKeys(row: StartupRow, h: Host, buf: []u8) error{WriteFailed}![]const u8 {
    if (row.keys) |k| return k;
    if (row.ids.len == 0) return "";
    var w = std.Io.Writer.fixed(buf);
    var chord_buf: [32]u8 = undefined;
    for (row.ids, 0..) |id, i| {
        if (i > 0) try w.writeAll("/");
        const chord = keybindings.tableFor(h).canonical(id) orelse return error.WriteFailed;
        try w.writeAll(try keybindings.chordText(chord, &chord_buf));
    }
    return w.buffered();
}

/// The decoder case of the chord the registry picked for an action on this
/// host: the bytes the terminal sends and the event they must produce.
pub fn canonicalCase(id: keybindings.Id, h: Host) ?Case {
    const chord = keybindings.tableFor(h).canonical(id) orelse return null;
    for (entries) |e| {
        const eid = e.id orelse continue;
        if (eid != id) continue;
        const c = e.chord orelse continue;
        if (!c.eql(chord)) continue;
        if (!advertisedOn(e, h)) continue;
        return .{ .bytes = e.bytes, .expect = e.expect };
    }
    return null;
}

/// Mouse bindings. These are terminal features, not key strokes: they only
/// fire because the renderer asks the terminal for mouse reports.
pub const MouseBinding = struct {
    keys: []const u8,
    action: []const u8,
};

pub const mouse_bindings = [_]MouseBinding{
    .{ .keys = "Scroll Up/Down", .action = "Scroll transcript" },
};

/// Input syntax that is not a key binding.
pub const syntax_lines = [_][]const u8{
    "!cmd           Run bash (include)",
    "!!cmd          Run bash (exclude)",
    "/              Commands",
};

/// The terminal reported the Kitty keyboard protocol, so the Kitty-only
/// bindings can be advertised. The reply to the protocol query is
/// "ESC [ ? <flags> u"; a terminal that does not speak Kitty never answers.
pub var kitty_supported: bool = false;

/// Note the Kitty flags the terminal reported.
pub fn noteKittyFlags() void {
    kitty_supported = true;
}

/// The host this program runs on.
pub fn host() Host {
    return .{
        .os = keybindings.detectOs(),
        .kitty = kitty_supported,
        .conpty = false,
        .terminal_paste = builtin.os.tag == .windows,
        .mouse = true,
    };
}

/// The host of a run, told whether the transcript has a viewport.
///
/// `viewport = false` is Pi's regular mode (`--tui-mode regular` in a Pi
/// profile): the inline renderer leaves finished output in the terminal's
/// own scrollback, never enables mouse reporting and binds no
/// `tui.altScreen.*` key (plan IR-3). The screen then shows no scroll, wheel,
/// prompt-jump or search row, and PageUp/PageDown are the editor's page keys.
pub fn hostFor(viewport: bool) Host {
    var h = host();
    if (!viewport) h.mouse = false;
    return h;
}

/// True when the entry can be advertised on this host.
pub fn advertisedOn(e: Entry, h: keybindings.Host) bool {
    // Pi's regular mode has no transcript viewport: no alt screen, no mouse
    // reporting, so `tui.altScreen.*` and the wheel are not bound at all
    // (plan section 1.10, IR-3).
    if (e.viewport_only and !h.mouse) return false;
    if (e.kitty_only and !h.kitty) return false;
    if (e.conpty_unreliable and h.conpty) return false;
    if (e.posix_only and h.windowsKeybindings()) return false;
    if (e.windows_only and !h.windowsKeybindings()) return false;
    // The terminal owns Ctrl+V on Windows, so the image paste needs the alt
    // chord there.
    if (h.terminal_paste and e.id == .clipboard_paste_image) {
        if (e.chord) |c| {
            if (c.ctrl and !c.alt and !c.shift) return false;
        }
    }
    return true;
}

/// True when the entry is the one the registry picked for this host.
pub fn isCanonical(e: Entry, h: keybindings.Host) bool {
    const id = e.id orelse return true;
    const chord = e.chord orelse return false;
    const table = keybindings.tableFor(h);
    const canonical = table.canonical(id) orelse return false;
    return canonical.eql(chord);
}

/// The entries the screen shows on this host. The count is returned; the
/// entries themselves are in `entries`, in screen order.
pub fn advertisedCount(h: keybindings.Host) usize {
    var n: usize = 0;
    for (entries) |e| {
        if (e.web and !web_access_cmds.published()) continue;
        if (!advertisedOn(e, h)) continue;
        if (e.id != null and !isCanonical(e, h)) continue;
        n += 1;
    }
    return n;
}

/// The display text of a chord: "Ctrl+Shift+P".
pub fn displayChord(chord: keybindings.Chord, buf: []u8) error{WriteFailed}![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (chord.ctrl) try w.writeAll("Ctrl+");
    if (chord.shift) try w.writeAll("Shift+");
    if (chord.alt) try w.writeAll("Alt+");
    try writeBase(&w, chord.base);
    return w.buffered();
}

fn writeBase(w: *std.Io.Writer, base: keybindings.Base) error{WriteFailed}!void {
    switch (base) {
        .char => |c| {
            if (c >= 'a' and c <= 'z') {
                try w.writeByte(c - 'a' + 'A');
            } else {
                try w.writeByte(c);
            }
        },
        .up => try w.writeAll("Up"),
        .down => try w.writeAll("Down"),
        .left => try w.writeAll("Left"),
        .right => try w.writeAll("Right"),
        .home => try w.writeAll("Home"),
        .end => try w.writeAll("End"),
        .page_up => try w.writeAll("PageUp"),
        .page_down => try w.writeAll("PageDown"),
        .enter => try w.writeAll("Enter"),
        .tab => try w.writeAll("Tab"),
        .escape => try w.writeAll("Esc"),
        .backspace => try w.writeAll("Backspace"),
        .delete => try w.writeAll("Delete"),
        .space => try w.writeAll("Space"),
    }
}

/// The chord of an action for this host, in the lower case style the
/// startup panel uses: "alt+p".
pub fn hostChordText(id: keybindings.Id, h: keybindings.Host, buf: []u8) error{WriteFailed}![]const u8 {
    const chord = keybindings.tableFor(h).canonical(id) orelse return error.WriteFailed;
    return keybindings.chordText(chord, buf);
}

/// Write the hotkeys screen for the host this program runs on.
pub fn writeText(out: *std.Io.Writer) !void {
    return writeTextFor(out, host());
}

/// Current shortcut labels shared by the native and Pi hotkeys documents.
pub const ComposerKeys = struct {
    stop: []const u8 = "Escape",
    center: []const u8 = "Left",
    voice: ?[]const u8 = "Alt+M",

    fn dictationRow(self: ComposerKeys) [2][]const u8 {
        const key = self.voice orelse return .{ "/voice record", "Start local dictation (Enter to finish)" };
        return .{ key, "Start or finish local dictation" };
    }
};

pub fn writeTextFor(out: *std.Io.Writer, h: keybindings.Host) !void {
    return writeTextWithKeys(out, h, .{});
}

pub fn writeTextWithKeys(out: *std.Io.Writer, h: keybindings.Host, shortcuts: ComposerKeys) !void {
    var buf: [32]u8 = undefined;
    try out.writeAll("Keyboard shortcuts:\n");
    for (entries) |e| {
        if (e.web and !web_access_cmds.published()) continue;
        if (!advertisedOn(e, h)) continue;
        if (e.id != null and !isCanonical(e, h)) continue;
        const keys = if (e.keys) |k|
            k
        else if (e.chord) |c|
            try displayChord(c, &buf)
        else
            "";
        // Without a viewport the key keeps its row but does something else:
        // PageUp/PageDown page the editor cursor (IR-3).
        const action = if (!h.mouse) e.action_without_viewport orelse e.action else e.action;
        try out.print("  {s:<15} {s}", .{ keys, action });
        if (e.note.len > 0) try out.print(" ({s})", .{e.note});
        try out.writeAll("\n");
    }
    try out.print("  {s:<15} Open command center (empty editor)\n  {s:<15} Stop running turn\n", .{ shortcuts.center, shortcuts.stop });
    const voice = shortcuts.dictationRow();
    try out.print("  {s:<15} {s}\n", .{ voice[0], voice[1] });
    for (mouse_bindings) |b| {
        if (!h.mouse) continue;
        try out.print("  {s:<15} {s}\n", .{ b.keys, b.action });
    }
    for (syntax_lines) |line| {
        try out.print("  {s}\n", .{line});
    }
}

// -- tests --

test "P23B the two pi-web-access rows follow the package" {
    const h = keybindings.Host{ .os = .windows, .kitty = true };
    const before = web_access_cmds.availability();
    defer web_access_cmds.setAvailability(before);
    var buf: [4096]u8 = undefined;

    // A run without the package has no extension shortcut and no row.
    web_access_cmds.setAvailability(.absent);
    var absent = std.Io.Writer.fixed(&buf);
    try writeTextFor(&absent, h);
    try std.testing.expect(std.mem.indexOf(u8, absent.buffered(), "Ctrl+Shift+S") == null);
    try std.testing.expect(std.mem.indexOf(u8, absent.buffered(), "Review search results") == null);

    // The run that loads it lists both, with the package's descriptions.
    web_access_cmds.setAvailability(.native);
    var buf2: [4096]u8 = undefined;
    var present = std.Io.Writer.fixed(&buf2);
    try writeTextFor(&present, h);
    try std.testing.expect(std.mem.indexOf(u8, present.buffered(), "Ctrl+Shift+S") != null);
    try std.testing.expect(std.mem.indexOf(u8, present.buffered(), "Review search results") != null);
    try std.testing.expect(std.mem.indexOf(u8, present.buffered(), "Ctrl+Shift+W") != null);
    try std.testing.expect(std.mem.indexOf(u8, present.buffered(), "Toggle web search activity") != null);
}

test "the Windows screen shows Alt+P, not Shift+Ctrl+P" {
    const h = keybindings.Host{ .os = .windows };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTextFor(&out.writer, h);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\n  Alt+P ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\n  Ctrl+Shift+P ") == null);
    // The Windows table binds the reverse cycle to Alt+P.
    try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+Q") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Alt+Q") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Alt+V") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+F") != null);
}

test "the POSIX screen shows Shift+Ctrl+P, not Alt+P" {
    const h = keybindings.Host{ .os = .posix };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTextFor(&out.writer, h);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\n  Ctrl+Shift+P ") != null);
    // Match the key column: Plan mode's Ctrl+Alt+P is a different chord.
    try std.testing.expect(std.mem.indexOf(u8, text, "\n  Alt+P ") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\n  Ctrl+Alt+P ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Alt+Enter") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+V") != null);
}

test "the Windows screen does not advertise the Kitty-only redo" {
    const h = keybindings.Host{ .os = .windows, .kitty = false };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTextFor(&out.writer, h);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Ctrl+Shift+Z") == null);

    // A Kitty terminal can produce it, so it is advertised there.
    const kitty = keybindings.Host{ .os = .windows, .kitty = true };
    var out2: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out2.deinit();
    try writeTextFor(&out2.writer, kitty);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "Ctrl+Shift+Z") != null);
}

test "the Windows screen does not advertise Ctrl+V for the image paste" {
    const h = keybindings.Host{ .os = .windows, .terminal_paste = true };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTextFor(&out.writer, h);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "Alt+V") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+V") == null);
}

test "IR3 hotkeys: regular+Pi hides scroll, wheel, prompt-jump and search rows" {
    // Pi's regular mode has no transcript viewport: the terminal owns the
    // wheel and selection, PageUp/PageDown page the editor cursor, and the
    // `tui.altScreen.*` keys are not bound at all (plan section 1.10, IR-3).
    // The screen must not advertise what the mode does not have; fullscreen
    // and native pz keep every row they had.
    const full = keybindings.Host{ .os = .posix, .kitty = true };
    // The regular host: no mouse reporting, so no viewport to scroll.
    const regular = keybindings.Host{ .os = .posix, .kitty = true, .mouse = false };

    var out_full: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_full.deinit();
    try writeTextFor(&out_full.writer, full);
    const full_text = out_full.written();
    for ([_][]const u8{
        "Scroll transcript (half page)", // Page Up/Down
        "Scroll transcript", // the wheel
        "Previous prompt",
        "Next prompt",
        "Search the transcript",
    }) |row| {
        try std.testing.expect(std.mem.indexOf(u8, full_text, row) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, full_text, "Scroll by page") == null);

    var out_reg: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_reg.deinit();
    try writeTextFor(&out_reg.writer, regular);
    const reg_text = out_reg.written();
    for ([_][]const u8{
        "Scroll transcript",
        "Previous prompt",
        "Next prompt",
        "Search the transcript",
        "Ctrl+Shift+F",
        "Ctrl+Shift+Up",
        "Ctrl+Shift+Down",
    }) |row| {
        try std.testing.expect(std.mem.indexOf(u8, reg_text, row) == null);
    }
    // PageUp/PageDown stay: in regular mode they page the editor cursor, as
    // pi's editor does (`tui.editor.pageUp`, editor.js:1643-1654).
    try std.testing.expect(std.mem.indexOf(u8, reg_text, "Page Up/Down") != null);
    try std.testing.expect(std.mem.indexOf(u8, reg_text, "Scroll by page") != null);
}

test "PZZ prompt history is discoverable in both hotkeys documents without Kitty support" {
    for ([_]keybindings.Os{ .windows, .posix }) |os| {
        const h = keybindings.Host{ .os = os, .kitty = false, .mouse = false };
        for ([_]bool{ false, true }) |pi| {
            var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer out.deinit();
            if (pi) try writePiTextFor(&out.writer, h, 120) else try writeTextFor(&out.writer, h);
            var rows = std.mem.splitScalar(u8, out.written(), '\n');
            while (rows.next()) |row| {
                if (std.mem.indexOf(u8, row, "Search prompt history") == null) continue;
                try std.testing.expect(std.mem.indexOf(u8, row, "Ctrl+R ") != null);
                break;
            } else return error.MissingHistoryShortcut;
        }
    }
}

test "VOICE-KEY both hotkeys documents follow the dictation shortcut" {
    const h = keybindings.Host{ .os = .windows };
    const Example = struct { keys: ComposerKeys, label: []const u8 };
    for ([_]Example{
        .{ .keys = .{}, .label = "Alt+M" },
        .{ .keys = .{ .voice = "Alt+I" }, .label = "Alt+I" },
        .{ .keys = .{ .voice = "F6", .stop = "F5" }, .label = "F6" },
        .{ .keys = .{ .voice = null }, .label = "/voice record" },
    }) |example| {
        const action: []const u8 = if (example.keys.voice == null)
            "Start local dictation (Enter to finish)"
        else
            "Start or finish local dictation";
        for ([_]bool{ false, true }) |pi| {
            var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer out.deinit();
            if (pi) try writePiTextWithKeys(&out.writer, h, 120, example.keys) else try writeTextWithKeys(&out.writer, h, example.keys);
            const text = out.written();
            try std.testing.expect(std.mem.indexOf(u8, text, "F9") == null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "local dictation"));
            var rows = std.mem.splitScalar(u8, text, '\n');
            while (rows.next()) |row| {
                const pos = std.mem.indexOf(u8, row, action) orelse continue;
                try std.testing.expectEqualStrings(example.label, std.mem.trim(u8, row[0..pos], " │"));
                break;
            } else return error.MissingDictationShortcut;
        }
    }
}

test "PZZ-23 both hotkeys documents name the key of the permission modes on every host" {
    for ([_]keybindings.Os{ .windows, .wsl, .posix }) |os| for ([_]bool{ false, true }) |pi| {
        const h = keybindings.Host{ .os = os, .kitty = false, .mouse = false };
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        if (pi) try writePiTextFor(&out.writer, h, 120) else try writeTextFor(&out.writer, h);
        const at = std.mem.indexOf(u8, out.written(), "Cycle permission mode") orelse return error.MissingPermissionShortcut;
        const line = std.mem.lastIndexOfScalar(u8, out.written()[0..at], '\n').?;
        try std.testing.expectEqualStrings("Alt+A", std.mem.trim(u8, out.written()[line..at], "\n │"));
    };
}

test "every advertised entry belongs to the registry" {
    // An app action that the screen shows must be the one the registry
    // picked for this host, so the screen can never drift from the table.
    for ([_]keybindings.Os{ .windows, .wsl, .posix }) |os| {
        const h = keybindings.Host{ .os = os };
        var shown: usize = 0;
        for (entries) |e| {
            if (!advertisedOn(e, h)) continue;
            if (e.id != null and !isCanonical(e, h)) continue;
            shown += 1;
            const id = e.id orelse continue;
            const chord = e.chord orelse continue;
            const table = keybindings.tableFor(h);
            try std.testing.expect(table.canonical(id) != null);
            try std.testing.expect(table.binds(id, chord));
        }
        try std.testing.expect(shown > 0);
        try std.testing.expectEqual(shown, advertisedCount(h));
    }
}

/// Write pi's `/hotkeys` document for a host and a terminal width.
///
/// pi's `handleHotkeysCommand` (`interactive-mode.js:5663-5770`) puts a
/// `DynamicBorder`, the title `Keyboard Shortcuts`, and one markdown document
/// with three `Key | Action` tables into the chat; pi's markdown renderer
/// draws a GFM table with `┌─┬─┐ … ├─┼─┤ … └─┴─┘` borders
/// (`markdown.js:renderTable`), wrapping a cell that does not fit its column.
/// The keys are pi's `keyDisplayText` of its default keybindings on this host
/// (`pi-tui/dist/keybindings.js`, `pi-coding-agent/dist/core/keybindings.js`).
///
/// The placement is pi's components' placement (UX-46b): `DynamicBorder`
/// prints `"─".repeat(Math.max(1, width))` (`dynamic-border.js:render`), so a
/// rule is the whole terminal width from column 0, and the `Markdown` row gets
/// `contentWidth = Math.max(1, width - this.paddingX * 2)` with a
/// `leftMargin = " ".repeat(this.paddingX)` in front of it
/// (`markdown.js:209`, `:253-262`) with `paddingX = 1`, so the title, the
/// headings and the tables start at column 1 at a content width of `width - 2`.
/// The transcript must not add its own one-column padding on top of that: this
/// text is pushed as a full-width document (`Transcript.documentText`).
pub fn writePiTextFor(out: *std.Io.Writer, h: keybindings.Host, width: usize) !void {
    return writePiTextWithKeys(out, h, width, .{});
}

pub fn writePiTextWithKeys(out: *std.Io.Writer, h: keybindings.Host, width: usize, shortcuts: ComposerKeys) !void {
    const w = if (width > 8) width else 8;
    const win = h.windowsKeybindings();
    try out.writeAll("\n");
    try piRepeat(out, "\xe2\x94\x80", w);
    try out.writeAll("\n Keyboard Shortcuts\n\n\n Navigation\n\n");
    try writePiTable(out, w, .{ "Key", "Action" }, &pi_nav_rows);
    try out.writeAll("\n Editing\n\n");
    try writePiTable(out, w, .{ "Key", "Action" }, &pi_edit_rows);
    try out.writeAll("\n Other\n\n");
    var other = piOtherRows(win, shortcuts);
    if (!std.mem.eql(u8, shortcuts.stop, "Escape")) {
        other[1][1] = "Cancel autocomplete";
        const rows = other ++ [1][2][]const u8{.{ shortcuts.stop, "Stop running turn" }};
        try writePiTable(out, w, .{ "Key", "Action" }, &rows);
    } else try writePiTable(out, w, .{ "Key", "Action" }, &other);
    try out.writeAll("\n");
    try piRepeat(out, "\xe2\x94\x80", w);
    try out.writeAll("\n");
}

/// pi's Navigation table (`interactive-mode.js:5704-5715`).
const pi_nav_rows = [_][2][]const u8{
    .{ "Up / Down / Left/Ctrl+B / Right/Ctrl+F", "Move cursor / browse history" },
    .{ "Ctrl+R", "Search prompt history" },
    .{ "Alt+Left/Ctrl+Left/Alt+B / Alt+Right/Ctrl+Right/Alt+F", "Move by word" },
    .{ "Home/Ctrl+A", "Start of line" },
    .{ "End/Ctrl+E", "End of line" },
    .{ "Ctrl+]", "Jump forward to character" },
    .{ "Ctrl+Alt+]", "Jump backward to character" },
    .{ "PageUp/Ctrl+PageUp / PageDown/Ctrl+PageDown", "Scroll by page" },
};

/// pi's Editing table (`interactive-mode.js:5718-5731`).
const pi_edit_rows = [_][2][]const u8{
    .{ "Enter", "Send message" },
    .{ "Shift+Enter/Ctrl+J", "New line" },
    .{ "Ctrl+W/Alt+Backspace", "Delete word backwards" },
    .{ "Alt+D/Alt+Delete", "Delete word forwards" },
    .{ "Ctrl+U", "Delete to start of line" },
    .{ "Ctrl+K", "Delete to end of line" },
    .{ "Ctrl+Y", "Paste the most-recently-deleted text" },
    .{ "Alt+Y", "Cycle through the deleted text after pasting" },
    .{ "Ctrl+-", "Undo" },
};

/// pi's Other table (`interactive-mode.js:5734-5763`). The rows pi rebinds on
/// Windows use the Windows chords there (`core/keybindings.js:13-65`:
/// `ctrl+q`, `alt+q`, `alt+v`, `alt+p`, no `ctrl+z` for suspend).
fn piOtherRows(win: bool, shortcuts: ComposerKeys) [21][2][]const u8 {
    return .{
        .{ "Tab", "Path completion / accept autocomplete" },
        .{ "Escape", "Cancel autocomplete / abort streaming" },
        .{ "Ctrl+C", "Clear editor (first) / exit (second)" },
        .{ "Ctrl+D", "Exit (when editor is empty)" },
        .{ if (win) "" else "Ctrl+Z", "Suspend to background" },
        .{ "Shift+Tab", "Cycle thinking level" },
        .{ "Alt+A", "Cycle permission mode" },
        .{ if (win) "Ctrl+P / Alt+P" else "Ctrl+P / Shift+Ctrl+P", "Cycle models" },
        .{ "Ctrl+L", "Open model selector" },
        .{ shortcuts.center, "Open command center (empty editor)" },
        .{ "Ctrl+O", "Toggle tool output expansion" },
        .{ "Ctrl+T", "Toggle thinking block visibility" },
        .{ "Ctrl+G", "Edit message in external editor" },
        shortcuts.dictationRow(),
        .{ "Ctrl+X", "Copy selection or last assistant message" },
        .{ if (win) "Ctrl+Q" else "Alt+Enter", "Queue follow-up message" },
        .{ if (win) "Alt+Q" else "Alt+Up", "Restore queued messages" },
        .{ if (win) "Alt+V" else "Ctrl+V", "Paste files on macOS, images, or text from clipboard" },
        .{ "/", "Slash commands" },
        .{ "!", "Run bash command" },
        .{ "!!", "Run bash command (excluded from context)" },
    };
}

fn piRepeat(out: *std.Io.Writer, s: []const u8, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) try out.writeAll(s);
}

/// The most rows one cell may wrap to: the tables' actions at a 20-column
/// terminal need at most that.
const max_cell_lines = 8;

/// Wrap one cell at `width` columns on spaces, pi's `wrapCellText`
/// (`markdown.js:679-691`, `wrapTextWithAnsi`): a word longer than the column
/// is cut at the column.
fn piWrapCell(text: []const u8, width: usize, lines: *[max_cell_lines][]const u8) usize {
    if (width == 0 or text.len == 0) {
        lines[0] = "";
        return 1;
    }
    var count: usize = 0;
    var start: usize = 0;
    while (start < text.len and count < max_cell_lines) {
        if (text.len - start <= width) {
            lines[count] = text[start..];
            count += 1;
            break;
        }
        const end = start + width;
        var cut = end;
        while (cut > start and text[cut] != ' ') : (cut -= 1) {}
        if (cut > start) {
            lines[count] = text[start..cut];
            count += 1;
            start = cut + 1;
        } else {
            lines[count] = text[start..end];
            count += 1;
            start = end;
        }
        while (start < text.len and text[start] == ' ') start += 1;
    }
    if (count == 0) {
        lines[0] = "";
        count = 1;
    }
    return count;
}

fn piLongestWord(text: []const u8, cap: usize) usize {
    var best: usize = 1;
    var it = std.mem.tokenizeAny(u8, text, " ");
    while (it.next()) |word| {
        const n = @min(word.len, cap);
        if (n > best) best = n;
    }
    return best;
}

/// Draw one two-column table the way pi's markdown renderer draws it
/// (`markdown.js:693-838`): the natural column widths when they fit, pi's
/// proportional shrink when they do not, and every line one column in (the
/// component's padding).
fn writePiTable(out: *std.Io.Writer, width: usize, header: [2][]const u8, rows: []const [2][]const u8) !void {
    const avail = if (width > 4) width - 2 else 1;
    const overhead: usize = 3 * 2 + 1;
    const cells_avail = if (avail > overhead) avail - overhead else 1;

    var natural = [2]usize{ header[0].len, header[1].len };
    var minw = [2]usize{ piLongestWord(header[0], 30), piLongestWord(header[1], 30) };
    for (rows) |row| {
        for (row, 0..) |cell, i| {
            if (cell.len > natural[i]) natural[i] = cell.len;
            const word = piLongestWord(cell, 30);
            if (word > minw[i]) minw[i] = word;
        }
    }
    for (0..2) |i| {
        if (minw[i] == 0) minw[i] = 1;
        if (minw[i] > cells_avail) minw[i] = cells_avail;
    }
    // pi's fallback when even the longest words do not fit: one cell for the
    // first column and the rest for the second.
    if (minw[0] + minw[1] > cells_avail) {
        minw[0] = 1;
        minw[1] = if (cells_avail > 2) cells_avail - 1 else 1;
    }
    const min_cells = minw[0] + minw[1];

    var widths = [2]usize{ minw[0], minw[1] };
    if (natural[0] + natural[1] + overhead <= avail) {
        for (0..2) |i| widths[i] = @max(natural[i], minw[i]);
    } else {
        var grow_potential: usize = 0;
        for (0..2) |i| grow_potential += if (natural[i] > minw[i]) natural[i] - minw[i] else 0;
        const extra = if (cells_avail > min_cells) cells_avail - min_cells else 0;
        var allocated: usize = 0;
        for (0..2) |i| {
            const delta = if (natural[i] > minw[i]) natural[i] - minw[i] else 0;
            const grow = if (grow_potential > 0) delta * extra / grow_potential else 0;
            widths[i] = minw[i] + grow;
            allocated += widths[i];
        }
        var remaining = if (cells_avail > allocated) cells_avail - allocated else 0;
        while (remaining > 0) {
            var grew = false;
            for (0..2) |i| {
                if (remaining == 0) break;
                if (widths[i] < natural[i]) {
                    widths[i] += 1;
                    remaining -= 1;
                    grew = true;
                }
            }
            if (!grew) break;
        }
    }

    // Top border: ┌─<w1>─┬─<w2>─┐ (one column in, the component's padding).
    try out.writeAll(" \xe2\x94\x8c\xe2\x94\x80");
    try piRepeat(out, "\xe2\x94\x80", widths[0]);
    try out.writeAll("\xe2\x94\x80\xe2\x94\xac\xe2\x94\x80");
    try piRepeat(out, "\xe2\x94\x80", widths[1]);
    try out.writeAll("\xe2\x94\x80\xe2\x94\x90\n");

    try writePiTableRow(out, header, widths);
    var ri: usize = 0;
    while (ri < rows.len) : (ri += 1) {
        try out.writeAll(" \xe2\x94\x9c\xe2\x94\x80");
        try piRepeat(out, "\xe2\x94\x80", widths[0]);
        try out.writeAll("\xe2\x94\x80\xe2\x94\xbc\xe2\x94\x80");
        try piRepeat(out, "\xe2\x94\x80", widths[1]);
        try out.writeAll("\xe2\x94\x80\xe2\x94\xa4\n");
        try writePiTableRow(out, rows[ri], widths);
    }
    try out.writeAll(" \xe2\x94\x94\xe2\x94\x80");
    try piRepeat(out, "\xe2\x94\x80", widths[0]);
    try out.writeAll("\xe2\x94\x80\xe2\x94\xb4\xe2\x94\x80");
    try piRepeat(out, "\xe2\x94\x80", widths[1]);
    try out.writeAll("\xe2\x94\x80\xe2\x94\x98\n");
}

/// One row of a pi table: `│ <cell> │ <cell> │`, one line per wrapped cell
/// line. (Pi draws the header row bold; this text goes into the transcript as
/// plain lines, so no ANSI sequence is written.)
fn writePiTableRow(out: *std.Io.Writer, cells: [2][]const u8, widths: [2]usize) !void {
    var lines: [2][max_cell_lines][]const u8 = undefined;
    var counts = [2]usize{ 0, 0 };
    for (0..2) |i| counts[i] = piWrapCell(cells[i], widths[i], &lines[i]);
    const row_lines = @max(counts[0], counts[1]);
    var l: usize = 0;
    while (l < row_lines) : (l += 1) {
        var i: usize = 0;
        try out.writeAll(" ");
        while (i < 2) : (i += 1) {
            const text = if (l < counts[i]) lines[i][l] else "";
            try out.writeAll(if (i == 0) "\xe2\x94\x82 " else " \xe2\x94\x82 ");
            try out.writeAll(text);
            var pad = widths[i] -| text.len;
            while (pad > 0) : (pad -= 1) try out.writeAll(" ");
        }
        try out.writeAll(" \xe2\x94\x82\n");
    }
}
