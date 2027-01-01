//! The keybinding table: which chord triggers which action, on this host.
//!
//! pz is Windows-first. The same action is bound to a different chord on
//! Windows and WSL than on a POSIX terminal, because the terminals differ:
//! Windows Terminal takes Ctrl+V for its own paste, cannot report
//! Shift+Ctrl+P, and delivers Alt+Enter unreliably, while a POSIX terminal
//! does the opposite. pi ships that table (src/core/keybindings.ts:62-67,
//! :73-118, :136-145) and pz reproduces it here.
//!
//! The table is the single source of truth for three things:
//!
//!   * which chord triggers an action on this host (the remap),
//!   * what the hotkeys screen advertises (KEY-09),
//!   * which user overrides collide (KEY2-03).
//!
//! The first chord of a host's list is the *canonical* one: it is the chord
//! the hotkeys screen advertises. The rest are aliases that also trigger the
//! action but are not advertised, so pz keeps every chord it always accepted
//! while the screen only shows the one the host can really produce.
const std = @import("std");
const builtin = @import("builtin");

/// The actions a key can trigger. The names mirror pi's binding ids so a
/// user keybinding file means the same thing in both programs.
pub const Id = enum {
    model_cycle_forward,
    model_cycle_backward,
    model_select,
    plan_toggle,
    tools_expand,
    thinking_toggle,
    thinking_cycle,
    permission_cycle,
    message_follow_up,
    message_dequeue,
    message_copy,
    clipboard_paste_image,
    editor_external,
    editor_undo,
    alt_screen_previous_prompt,
    alt_screen_next_prompt,
    alt_screen_search,

    /// pi's binding name for this action ("app.model.cycleBackward").
    pub fn piName(self: Id) []const u8 {
        return switch (self) {
            .model_cycle_forward => "app.model.cycleForward",
            .model_cycle_backward => "app.model.cycleBackward",
            .model_select => "app.model.select",
            .plan_toggle => "pi-plan.toggle",
            .tools_expand => "app.tools.expand",
            .thinking_toggle => "app.thinking.toggle",
            .thinking_cycle => "app.thinking.cycle",
            // pz's own: Pi has no permission modes.
            .permission_cycle => "pz.permission.cycle",
            .message_follow_up => "app.message.followUp",
            .message_dequeue => "app.message.dequeue",
            .message_copy => "app.message.copy",
            .clipboard_paste_image => "app.clipboard.pasteImage",
            .editor_external => "app.editor.external",
            .editor_undo => "tui.editor.undo",
            .alt_screen_previous_prompt => "tui.altScreen.previousPrompt",
            .alt_screen_next_prompt => "tui.altScreen.nextPrompt",
            .alt_screen_search => "tui.altScreen.search",
        };
    }

    /// The pi binding name of an action, or null when the name is unknown.
    pub fn fromPiName(name: []const u8) ?Id {
        inline for (comptime std.enums.values(Id)) |id| {
            if (std.mem.eql(u8, id.piName(), name)) return id;
        }
        return null;
    }
};

/// The base key of a chord, without the modifiers.
pub const Base = union(enum) {
    /// A printable ASCII key. Letters are lower case; the shift modifier
    /// carries the case.
    char: u8,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    enter,
    tab,
    escape,
    backspace,
    delete,
    space,
};

/// A key with its modifiers, in the canonical order ctrl, shift, alt.
pub const Chord = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    base: Base,

    pub fn eql(a: Chord, b: Chord) bool {
        if (a.ctrl != b.ctrl or a.shift != b.shift or a.alt != b.alt) return false;
        if (std.meta.activeTag(a.base) != std.meta.activeTag(b.base)) return false;
        return switch (a.base) {
            .char => |c| switch (b.base) {
                .char => |d| c == d,
                else => false,
            },
            else => true,
        };
    }
};

pub const ParseError = error{InvalidChord};

/// Parse a key id ("ctrl+shift+p", "alt+enter", "ctrl+up") into a chord.
pub fn parseChord(text: []const u8) ParseError!Chord {
    var chord = Chord{ .base = .{ .char = 0 } };
    var base_set = false;
    var it = std.mem.splitScalar(u8, text, '+');
    while (it.next()) |part| {
        if (part.len == 0) return error.InvalidChord;
        if (std.mem.eql(u8, part, "ctrl")) {
            chord.ctrl = true;
        } else if (std.mem.eql(u8, part, "shift")) {
            chord.shift = true;
        } else if (std.mem.eql(u8, part, "alt") or std.mem.eql(u8, part, "option")) {
            chord.alt = true;
        } else if (base_set) {
            return error.InvalidChord;
        } else {
            chord.base = try parseBase(part);
            // An upper case letter carries the shift modifier.
            if (chord.base == .char and chord.base.char >= 'A' and chord.base.char <= 'Z') {
                chord.base.char += 'a' - 'A';
                chord.shift = true;
            }
            base_set = true;
        }
    }
    if (!base_set) return error.InvalidChord;
    return chord;
}

fn parseBase(part: []const u8) ParseError!Base {
    if (part.len == 1) {
        const c = part[0];
        if (c >= 'a' and c <= 'z') return .{ .char = c };
        if (c >= 'A' and c <= 'Z') return .{ .char = c };
        if (c >= '0' and c <= '9') return .{ .char = c };
        return error.InvalidChord;
    }
    const named = [_]struct { name: []const u8, base: Base }{
        .{ .name = "up", .base = .up },
        .{ .name = "down", .base = .down },
        .{ .name = "left", .base = .left },
        .{ .name = "right", .base = .right },
        .{ .name = "home", .base = .home },
        .{ .name = "end", .base = .end },
        .{ .name = "pageup", .base = .page_up },
        .{ .name = "page_up", .base = .page_up },
        .{ .name = "pagedown", .base = .page_down },
        .{ .name = "page_down", .base = .page_down },
        .{ .name = "enter", .base = .enter },
        .{ .name = "return", .base = .enter },
        .{ .name = "tab", .base = .tab },
        .{ .name = "esc", .base = .escape },
        .{ .name = "escape", .base = .escape },
        .{ .name = "backspace", .base = .backspace },
        .{ .name = "delete", .base = .delete },
        .{ .name = "space", .base = .space },
    };
    for (named) |n| {
        if (std.mem.eql(u8, n.name, part)) return n.base;
    }
    return error.InvalidChord;
}

/// The canonical text of a chord: "ctrl+shift+p". The modifiers are written
/// in the order ctrl, shift, alt, which is how the hotkeys screen shows them.
pub fn chordText(chord: Chord, buf: []u8) error{WriteFailed}![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (chord.ctrl) try w.writeAll("ctrl+");
    if (chord.shift) try w.writeAll("shift+");
    if (chord.alt) try w.writeAll("alt+");
    switch (chord.base) {
        .char => |c| try w.writeByte(c),
        else => try w.writeAll(baseText(chord.base)),
    }
    return w.buffered();
}

fn baseText(base: Base) []const u8 {
    return switch (base) {
        .char => unreachable,
        .up => "up",
        .down => "down",
        .left => "left",
        .right => "right",
        .home => "home",
        .end => "end",
        .page_up => "pageup",
        .page_down => "pagedown",
        .enter => "enter",
        .tab => "tab",
        .escape => "esc",
        .backspace => "backspace",
        .delete => "delete",
        .space => "space",
    };
}

/// The host operating system class. WSL is Linux with a Microsoft kernel:
/// the terminals there behave like the Windows ones.
pub const Os = enum {
    windows,
    wsl,
    posix,
};

/// Detect the host OS class.
pub fn detectOs() Os {
    if (builtin.os.tag == .windows) return .windows;
    if (builtin.os.tag == .linux) {
        // WSL reports a Microsoft kernel release.
        const uts = std.posix.uname();
        const release = std.mem.sliceTo(&uts.release, 0);
        if (std.mem.indexOf(u8, release, "microsoft") != null or
            std.mem.indexOf(u8, release, "WSL") != null) return .wsl;
    }
    return .posix;
}

/// pi's `useWindowsKeybindings` (src/core/keybindings.ts:70-75): Windows and
/// WSL share one key table, a POSIX terminal another.
pub fn useWindowsKeybindings(os: Os) bool {
    return os == .windows or os == .wsl;
}

/// What the host can do. The capabilities decide which bindings the hotkeys
/// screen may advertise: a binding whose bytes the terminal never sends is a
/// binding that cannot fire (KEY-09).
pub const Host = struct {
    os: Os,
    /// The terminal honours the Kitty keyboard protocol (ESC [ > 1 u), so it
    /// can report Shift+Ctrl+letter.
    kitty: bool = false,
    /// The input arrives through a ConPTY (Windows Terminal).
    conpty: bool = false,
    /// The terminal takes Ctrl+V for its own paste.
    terminal_paste: bool = false,
    /// The transcript has a scrollable viewport and mouse reporting is on
    /// (`?1000h/?1006h`), so the wheel and the `tui.altScreen.*` keys scroll
    /// it. Pi's alt-screen mode has such a viewport; Pi's regular mode has
    /// neither, and the hotkeys screen drops those rows there (plan IR-3).
    mouse: bool = true,

    pub fn windowsKeybindings(self: Host) bool {
        return useWindowsKeybindings(self.os);
    }
};

/// One action and the chords that trigger it on each host. The first chord
/// of a list is the canonical one and the only one the hotkeys screen shows.
pub const Definition = struct {
    id: Id,
    posix: []const Chord,
    windows: []const Chord,
    description: []const u8,
};

const ctrl_p = Chord{ .ctrl = true, .base = .{ .char = 'p' } };
const shift_ctrl_p = Chord{ .ctrl = true, .shift = true, .base = .{ .char = 'p' } };
const alt_p = Chord{ .alt = true, .base = .{ .char = 'p' } };
const ctrl_l = Chord{ .ctrl = true, .base = .{ .char = 'l' } };
const ctrl_o = Chord{ .ctrl = true, .base = .{ .char = 'o' } };
const ctrl_t = Chord{ .ctrl = true, .base = .{ .char = 't' } };
const shift_tab = Chord{ .shift = true, .base = .tab };
const alt_a = Chord{ .alt = true, .base = .{ .char = 'a' } };
const alt_enter = Chord{ .alt = true, .base = .enter };
const ctrl_q = Chord{ .ctrl = true, .base = .{ .char = 'q' } };
const alt_q = Chord{ .alt = true, .base = .{ .char = 'q' } };
const alt_up = Chord{ .alt = true, .base = .up };
const ctrl_x = Chord{ .ctrl = true, .base = .{ .char = 'x' } };
const ctrl_v = Chord{ .ctrl = true, .base = .{ .char = 'v' } };
const alt_v = Chord{ .alt = true, .base = .{ .char = 'v' } };
const ctrl_g = Chord{ .ctrl = true, .base = .{ .char = 'g' } };
const ctrl_z = Chord{ .ctrl = true, .base = .{ .char = 'z' } };
const alt_z = Chord{ .alt = true, .base = .{ .char = 'z' } };
const ctrl_up = Chord{ .ctrl = true, .base = .up };
const ctrl_down = Chord{ .ctrl = true, .base = .down };
const ctrl_shift_up = Chord{ .ctrl = true, .shift = true, .base = .up };
const ctrl_shift_down = Chord{ .ctrl = true, .shift = true, .base = .down };
const ctrl_f = Chord{ .ctrl = true, .base = .{ .char = 'f' } };
const ctrl_shift_f = Chord{ .ctrl = true, .shift = true, .base = .{ .char = 'f' } };

/// The registry. The Windows list is pi's Windows/WSL table; the POSIX list
/// is pi's POSIX table with pz's own additions kept as aliases.
pub const definitions = [_]Definition{
    .{
        .id = .plan_toggle,
        .posix = &.{.{ .ctrl = true, .alt = true, .base = .{ .char = 'p' } }},
        .windows = &.{.{ .ctrl = true, .alt = true, .base = .{ .char = 'p' } }},
        .description = "Toggle Plan mode",
    },
    .{
        .id = .model_cycle_forward,
        .posix = &.{ctrl_p},
        .windows = &.{ctrl_p},
        .description = "Cycle to next model",
    },
    .{
        .id = .model_cycle_backward,
        // POSIX: Shift+Ctrl+P. Windows: Alt+P, because Windows Terminal
        // cannot report Shift+Ctrl+P (pi: src/core/keybindings.ts:111-116).
        .posix = &.{ shift_ctrl_p, alt_p },
        .windows = &.{ alt_p, shift_ctrl_p },
        .description = "Cycle to previous model",
    },
    .{
        .id = .model_select,
        .posix = &.{ctrl_l},
        .windows = &.{ctrl_l},
        .description = "Open model selector",
    },
    .{
        .id = .tools_expand,
        .posix = &.{ctrl_o},
        .windows = &.{ctrl_o},
        .description = "Toggle tool output",
    },
    .{
        .id = .thinking_toggle,
        .posix = &.{ctrl_t},
        .windows = &.{ctrl_t},
        .description = "Toggle thinking blocks",
    },
    .{
        .id = .thinking_cycle,
        .posix = &.{shift_tab},
        .windows = &.{shift_tab},
        .description = "Cycle thinking level",
    },
    .{
        // Alt plus a letter reaches pz in every terminal: as ESC and the
        // letter, or as a Kitty or modifyOtherKeys sequence.
        .id = .permission_cycle,
        .posix = &.{alt_a},
        .windows = &.{alt_a},
        .description = "Cycle permission mode",
    },
    .{
        .id = .message_follow_up,
        // POSIX: Alt+Enter. Windows: Ctrl+Q, because Alt+Enter does not
        // survive the ConPTY key mapping (pi: :136-141).
        .posix = &.{ alt_enter, ctrl_q },
        .windows = &.{ ctrl_q, alt_enter },
        .description = "Queue follow-up message",
    },
    .{
        .id = .message_dequeue,
        // POSIX: Alt+Up. Windows: Alt+Q (pi: :142-145).
        .posix = &.{ alt_up, alt_q },
        .windows = &.{ alt_q, alt_up },
        .description = "Restore queued messages",
    },
    .{
        .id = .message_copy,
        .posix = &.{ctrl_x},
        .windows = &.{ctrl_x},
        .description = "Copy message to clipboard",
    },
    .{
        .id = .clipboard_paste_image,
        // POSIX: Ctrl+V. Windows: Alt+V, because the terminal takes Ctrl+V
        // for its own paste (pi: :143-145).
        .posix = &.{ ctrl_v, alt_v },
        .windows = &.{ alt_v, ctrl_v },
        .description = "Paste image from clipboard",
    },
    .{
        .id = .editor_external,
        .posix = &.{ctrl_g},
        .windows = &.{ctrl_g},
        .description = "Open external editor",
    },
    .{
        .id = .editor_undo,
        // pz decodes Ctrl+Z on every host; on WSL pi uses Alt+Z
        // (pi: :96-99), which pz accepts as an alias.
        .posix = &.{ ctrl_z, alt_z },
        .windows = &.{ ctrl_z, alt_z },
        .description = "Undo",
    },
    .{
        .id = .alt_screen_previous_prompt,
        .posix = &.{ ctrl_shift_up, ctrl_up },
        .windows = &.{ctrl_up},
        .description = "Jump to previous prompt",
    },
    .{
        .id = .alt_screen_next_prompt,
        .posix = &.{ ctrl_shift_down, ctrl_down },
        .windows = &.{ctrl_down},
        .description = "Jump to next prompt",
    },
    .{
        .id = .alt_screen_search,
        // POSIX: Ctrl+Shift+F. Windows: Ctrl+F (pi: pi-tui keybindings.ts).
        .posix = &.{ctrl_shift_f},
        .windows = &.{ctrl_f},
        .description = "Search the transcript",
    },
};

/// The resolved table for one host.
pub const Table = struct {
    host: Host,

    /// The chords bound to an action on this host, canonical one first.
    pub fn keysFor(self: Table, id: Id) []const Chord {
        const def = definitionFor(id);
        return if (self.host.windowsKeybindings()) def.windows else def.posix;
    }

    /// The chord the hotkeys screen advertises for an action.
    pub fn canonical(self: Table, id: Id) ?Chord {
        const keys = self.keysFor(id);
        return if (keys.len == 0) null else keys[0];
    }

    /// True when the chord triggers the action on this host.
    pub fn binds(self: Table, id: Id, chord: Chord) bool {
        for (self.keysFor(id)) |k| {
            if (k.eql(chord)) return true;
        }
        return false;
    }
};

/// The definition of an action.
pub fn definitionFor(id: Id) Definition {
    for (definitions) |d| {
        if (d.id == id) return d;
    }
    unreachable;
}

/// The table of a host.
pub fn tableFor(host: Host) Table {
    return .{ .host = host };
}

// -- user bindings (KEY2-03) --

/// A user override: the action and the chords that replace its defaults.
pub const Override = struct {
    id: Id,
    chords: []const Chord,
};

/// A chord that more than one user binding claims.
pub const Conflict = struct {
    chord: Chord,
    ids: []const Id,
};

/// The user bindings and the conflicts between them. A conflict is not an
/// error: the first binding that claims the chord keeps it and the screen
/// reports the collision, so an ambiguous keybinding is visible instead of
/// silent.
pub const Manager = struct {
    user: []const Override = &.{},

    /// The chords bound to an action, with the user overrides applied.
    pub fn chordsFor(self: Manager, base: Table, id: Id) []const Chord {
        for (self.user) |o| {
            if (o.id == id) return o.chords;
        }
        return base.keysFor(id);
    }

    /// The chords claimed by more than one user binding. The caller owns the
    /// returned slice.
    pub fn conflicts(self: Manager, alloc: std.mem.Allocator) ![]Conflict {
        var out: std.ArrayList(Conflict) = .empty;
        errdefer {
            for (out.items) |c| alloc.free(c.ids);
            out.deinit(alloc);
        }
        for (self.user) |o| {
            for (o.chords) |chord| {
                var ids: std.ArrayList(Id) = .empty;
                errdefer ids.deinit(alloc);
                for (self.user) |other| {
                    for (other.chords) |c| {
                        if (c.eql(chord)) {
                            if (!idsContains(ids.items, other.id)) ids.append(alloc, other.id) catch return error.OutOfMemory;
                        }
                    }
                }
                if (ids.items.len > 1) {
                    // Report the conflict once, at the first claimant.
                    var already = false;
                    for (out.items) |c| {
                        if (c.chord.eql(chord)) already = true;
                    }
                    if (!already) {
                        out.append(alloc, .{ .chord = chord, .ids = try ids.toOwnedSlice(alloc) }) catch return error.OutOfMemory;
                    }
                }
                ids.deinit(alloc);
            }
        }
        return out.toOwnedSlice(alloc);
    }
};

fn idsContains(ids: []const Id, id: Id) bool {
    for (ids) |i| {
        if (i == id) return true;
    }
    return false;
}

/// Read the user bindings from a JSON object: {"app.model.cycleBackward":
/// "alt+p"} or {"app.model.cycleBackward": ["alt+p", "ctrl+shift+p"]}.
/// An unknown action name is an error, never a silent drop.
pub fn parseUserBindings(alloc: std.mem.Allocator, text: []const u8) ![]Override {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch
        return error.KeybindingsUnreadable;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.KeybindingsUnreadable,
    };
    var out: std.ArrayList(Override) = .empty;
    errdefer {
        for (out.items) |o| alloc.free(o.chords);
        out.deinit(alloc);
    }
    var it = root.iterator();
    while (it.next()) |entry| {
        const id = Id.fromPiName(entry.key_ptr.*) orelse return error.UnknownBinding;
        var chords: std.ArrayList(Chord) = .empty;
        errdefer chords.deinit(alloc);
        switch (entry.value_ptr.*) {
            .string => |s| {
                const c = parseChord(s) catch return error.InvalidChord;
                try chords.append(alloc, c);
            },
            .array => |arr| {
                for (arr.items) |item| {
                    const s = switch (item) {
                        .string => |x| x,
                        else => return error.InvalidChord,
                    };
                    const c = parseChord(s) catch return error.InvalidChord;
                    try chords.append(alloc, c);
                }
            },
            else => return error.InvalidChord,
        }
        try out.append(alloc, .{ .id = id, .chords = try chords.toOwnedSlice(alloc) });
    }
    return out.toOwnedSlice(alloc);
}


// -- tests --

test "runtime host detection selects a usable canonical binding" {
    const host = Host{ .os = detectOs() };
    if (builtin.os.tag == .linux) try std.testing.expect(host.os == .posix or host.os == .wsl);
    const table = tableFor(host);
    const canonical = table.canonical(.model_cycle_backward) orelse return error.MissingCanonicalBinding;
    var buf: [32]u8 = undefined;
    const text = try chordText(canonical, &buf);
    try std.testing.expectEqualStrings(switch (host.os) {
        .windows, .wsl => "alt+p",
        .posix => "ctrl+shift+p",
    }, text);
    const parsed = try parseChord(text);
    try std.testing.expect(canonical.eql(parsed));
    try std.testing.expect(table.binds(.model_cycle_backward, parsed));
    try std.testing.expect(!table.binds(.model_cycle_forward, parsed));
}

test "the Windows table is pi's Windows table" {
    const win = tableFor(.{ .os = .windows });
    try std.testing.expect(chordEq(win.canonical(.model_cycle_backward).?, alt_p));
    try std.testing.expect(chordEq(win.canonical(.message_follow_up).?, ctrl_q));
    try std.testing.expect(chordEq(win.canonical(.message_dequeue).?, alt_q));
    try std.testing.expect(chordEq(win.canonical(.clipboard_paste_image).?, alt_v));
    try std.testing.expect(chordEq(win.canonical(.alt_screen_search).?, ctrl_f));
    try std.testing.expect(chordEq(win.canonical(.alt_screen_previous_prompt).?, ctrl_up));
    try std.testing.expect(chordEq(win.canonical(.alt_screen_next_prompt).?, ctrl_down));
    try std.testing.expect(chordEq(win.canonical(.editor_undo).?, ctrl_z));
}

test "the POSIX table is pi's POSIX table" {
    const posix = tableFor(.{ .os = .posix });
    try std.testing.expect(chordEq(posix.canonical(.model_cycle_backward).?, shift_ctrl_p));
    try std.testing.expect(chordEq(posix.canonical(.message_follow_up).?, alt_enter));
    try std.testing.expect(chordEq(posix.canonical(.message_dequeue).?, alt_up));
    try std.testing.expect(chordEq(posix.canonical(.clipboard_paste_image).?, ctrl_v));
    try std.testing.expect(chordEq(posix.canonical(.alt_screen_search).?, ctrl_shift_f));
    try std.testing.expect(chordEq(posix.canonical(.alt_screen_previous_prompt).?, ctrl_shift_up));
    try std.testing.expect(chordEq(posix.canonical(.alt_screen_next_prompt).?, ctrl_shift_down));
}

test "WSL shares the Windows table" {
    try std.testing.expect(useWindowsKeybindings(.windows));
    try std.testing.expect(useWindowsKeybindings(.wsl));
    try std.testing.expect(!useWindowsKeybindings(.posix));
    const wsl = tableFor(.{ .os = .wsl });
    try std.testing.expect(chordEq(wsl.canonical(.model_cycle_backward).?, alt_p));
}

test "an alias chord still triggers the action" {
    const win = tableFor(.{ .os = .windows });
    try std.testing.expect(win.binds(.model_cycle_backward, shift_ctrl_p));
    try std.testing.expect(win.binds(.model_cycle_backward, alt_p));
    const posix = tableFor(.{ .os = .posix });
    try std.testing.expect(posix.binds(.model_cycle_backward, alt_p));
    try std.testing.expect(!posix.binds(.model_cycle_forward, alt_p));
}

test "PZZ-23 no chord of a host triggers two actions" {
    for ([_]Os{ .windows, .posix }) |os| {
        const table = tableFor(.{ .os = os });
        for (std.enums.values(Id)) |id| for (table.keysFor(id)) |chord| for (std.enums.values(Id)) |other| {
            errdefer std.debug.print("{s}: {s} and {s}\n", .{ @tagName(os), @tagName(id), @tagName(other) });
            try std.testing.expectEqual(id == other, table.binds(other, chord));
        };
    }
}

test "parseChord reads the canonical ids" {
    try std.testing.expect(chordEq((try parseChord("ctrl+p")), ctrl_p));
    try std.testing.expect(chordEq((try parseChord("shift+ctrl+p")), shift_ctrl_p));
    try std.testing.expect(chordEq((try parseChord("alt+p")), alt_p));
    try std.testing.expect(chordEq((try parseChord("ctrl+shift+up")), ctrl_shift_up));
    try std.testing.expect(chordEq((try parseChord("alt+enter")), alt_enter));
    try std.testing.expect(chordEq((try parseChord("shift+tab")), shift_tab));
    // An upper case letter carries the shift modifier.
    try std.testing.expect(chordEq((try parseChord("ctrl+P")), shift_ctrl_p));
    // The modifier order does not matter.
    try std.testing.expect(chordEq((try parseChord("alt+shift+ctrl+p")), .{ .ctrl = true, .shift = true, .alt = true, .base = .{ .char = 'p' } }));
}

test "parseChord rejects nonsense" {
    try std.testing.expectError(error.InvalidChord, parseChord(""));
    try std.testing.expectError(error.InvalidChord, parseChord("ctrl"));
    try std.testing.expectError(error.InvalidChord, parseChord("ctrl+"));
    try std.testing.expectError(error.InvalidChord, parseChord("hyper+p"));
    try std.testing.expectError(error.InvalidChord, parseChord("ctrl+p+q"));
}

test "chordText writes the canonical form" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ctrl+shift+p", try chordText(shift_ctrl_p, &buf));
    try std.testing.expectEqualStrings("alt+p", try chordText(alt_p, &buf));
    try std.testing.expectEqualStrings("ctrl+shift+up", try chordText(ctrl_shift_up, &buf));
    try std.testing.expectEqualStrings("shift+tab", try chordText(shift_tab, &buf));
}

test "a user binding replaces the default chords" {
    const mgr = Manager{ .user = &.{.{ .id = .model_cycle_backward, .chords = &.{ctrl_q} }} };
    const base = tableFor(.{ .os = .windows });
    try std.testing.expect(chordEq(mgr.chordsFor(base, .model_cycle_backward)[0], ctrl_q));
    // An action without an override keeps its default.
    try std.testing.expect(chordEq(mgr.chordsFor(base, .model_select)[0], ctrl_l));
}

test "two user bindings on one chord are a conflict" {
    const alloc = std.testing.allocator;
    const mgr = Manager{ .user = &.{
        .{ .id = .model_cycle_backward, .chords = &.{ctrl_q} },
        .{ .id = .message_follow_up, .chords = &.{ctrl_q} },
    } };
    const conflicts = try mgr.conflicts(alloc);
    defer {
        for (conflicts) |c| alloc.free(c.ids);
        alloc.free(conflicts);
    }
    try std.testing.expectEqual(@as(usize, 1), conflicts.len);
    try std.testing.expect(chordEq(conflicts[0].chord, ctrl_q));
    try std.testing.expectEqual(@as(usize, 2), conflicts[0].ids.len);
}

test "distinct user bindings do not conflict" {
    const alloc = std.testing.allocator;
    const mgr = Manager{ .user = &.{
        .{ .id = .model_cycle_backward, .chords = &.{ctrl_q} },
        .{ .id = .message_follow_up, .chords = &.{alt_q} },
    } };
    const conflicts = try mgr.conflicts(alloc);
    defer alloc.free(conflicts);
    try std.testing.expectEqual(@as(usize, 0), conflicts.len);
}

test "user bindings load from JSON and reject unknown names" {
    const alloc = std.testing.allocator;
    const overrides = try parseUserBindings(alloc,
        \\{"app.model.cycleBackward": "alt+p", "app.message.followUp": ["ctrl+q", "alt+enter"]}
    );
    defer {
        for (overrides) |o| alloc.free(o.chords);
        alloc.free(overrides);
    }
    try std.testing.expectEqual(@as(usize, 2), overrides.len);
    try std.testing.expectEqual(Id.model_cycle_backward, overrides[0].id);
    try std.testing.expect(chordEq(overrides[0].chords[0], alt_p));
    try std.testing.expectEqual(@as(usize, 2), overrides[1].chords.len);

    try std.testing.expectError(error.UnknownBinding, parseUserBindings(alloc,
        \\{"app.nope": "alt+p"}
    ));
}

fn chordEq(a: Chord, b: Chord) bool {
    return a.eql(b);
}
