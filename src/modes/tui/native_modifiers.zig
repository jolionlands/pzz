//! The live modifier state of the keyboard.
//!
//! The bytes of an input sequence do not always say which modifiers were
//! held. A terminal that cannot report Shift+Ctrl+letter sends the bare
//! control code, so `Ctrl+P` and `Shift+Ctrl+P` arrive identically and the
//! reverse model cycle is unreachable (KEY-01). pi answers this with a
//! native addon (src/tui/native-modifiers.ts:21-58) that reads the modifier
//! state of the console; pz does the same with the Win32 API.
//!
//! The reading comes from `GetAsyncKeyState`, the physical state of the
//! modifier keys, and `GetKeyState`, the state of the calling thread's
//! keyboard input. Both live in user32, which pz does not link, so they are
//! resolved at run time with LoadLibrary/GetProcAddress: when user32 cannot
//! be loaded the state stays unknown and nothing is guessed.
//!
//! Caveat, stated plainly: under a ConPTY (Windows Terminal) the console is
//! fed by a byte stream, so the state belongs to the keyboard of the machine
//! the terminal runs on. For a local terminal that is the keyboard the user
//! is typing on, so the reading is the right one; over SSH or a remote
//! session it is not, and the state must not be trusted. The decoder only
//! uses it to tell two chords apart, never to invent a chord the byte
//! stream did not carry.
const std = @import("std");
const builtin = @import("builtin");
const keybindings = @import("../../core/keybindings.zig");

const win = std.os.windows;

// 0.17 std.os.windows dropped the console externs; local ABI decls.
extern "kernel32" fn GetConsoleMode(hConsoleHandle: win.HANDLE, lpMode: *win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) Handle;
extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

/// A Win32 handle that may be null. The Win32 API returns NULL when there is
/// no console, and std.os.windows.HANDLE cannot be null.
const Handle = ?*anyopaque;

const STD_INPUT_HANDLE: win.DWORD = 0xFFFFFFF6;

/// The virtual keys of the modifiers.
const VK_SHIFT: i32 = 0x10;
const VK_CONTROL: i32 = 0x11;
const VK_MENU: i32 = 0x12;

const AsyncKeyStateFn = *const fn (i32) callconv(.winapi) i16;
const KeyStateFn = *const fn (i32) callconv(.winapi) i16;

/// The resolved user32 entry points. The cache holds 0 for "not looked up
/// yet" and 1 for "not there"; any other value is the function pointer.
var async_key_state_cache: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var key_state_cache: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

fn resolve(comptime name: [:0]const u8, cache: *std.atomic.Value(usize)) ?usize {
    const cached = cache.load(.acquire);
    if (cached != 0) return if (cached == 1) null else cached;
    const lib = LoadLibraryA("user32.dll") orelse {
        cache.store(1, .release);
        return null;
    };
    const p = GetProcAddress(lib, name) orelse {
        cache.store(1, .release);
        return null;
    };
    const addr = @intFromPtr(p);
    cache.store(addr, .release);
    return addr;
}

fn asyncKeyState() ?AsyncKeyStateFn {
    const addr = resolve("GetAsyncKeyState", &async_key_state_cache) orelse return null;
    const f: AsyncKeyStateFn = @ptrFromInt(addr);
    return f;
}

fn keyState() ?KeyStateFn {
    const addr = resolve("GetKeyState", &key_state_cache) orelse return null;
    const f: KeyStateFn = @ptrFromInt(addr);
    return f;
}

/// Where a modifier reading came from.
pub const Source = enum {
    /// No console, or no user32: the state is unknown.
    none,
    /// The physical state of the modifier keys.
    physical,
};

/// The modifier state at the moment a key was read.
pub const State = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    source: Source = .none,

    /// True when a state could be read at all.
    pub fn known(self: State) bool {
        return self.source != .none;
    }
};

/// True when the process has a console input handle.
pub fn consoleAttached() bool {
    if (builtin.os.tag != .windows) return false;
    const h = GetStdHandle(STD_INPUT_HANDLE) orelse return false;
    if (h == win.INVALID_HANDLE_VALUE) return false;
    var mode: win.DWORD = 0;
    return GetConsoleMode(h, &mode) != 0;
}

/// The modifier state of the keyboard right now.
pub fn read() State {
    if (builtin.os.tag != .windows) return .{};
    if (!consoleAttached()) return .{};

    var shift = false;
    var ctrl = false;
    var alt = false;
    var found = false;
    if (asyncKeyState()) |fn_async| {
        shift = down(fn_async(VK_SHIFT));
        ctrl = down(fn_async(VK_CONTROL));
        alt = down(fn_async(VK_MENU));
        found = true;
    } else if (keyState()) |fn_key| {
        shift = down(fn_key(VK_SHIFT));
        ctrl = down(fn_key(VK_CONTROL));
        alt = down(fn_key(VK_MENU));
        found = true;
    }
    if (!found) return .{};
    if (!shift and !ctrl and !alt) return .{ .source = .physical };
    return .{
        .shift = shift,
        .ctrl = ctrl,
        .alt = alt,
        .source = .physical,
    };
}

/// The high order bit of a key state says the key is down.
fn down(state: i16) bool {
    return (@as(u16, @bitCast(state)) & 0x8000) != 0;
}

/// The chord a bare control byte stands for. The control byte of a letter is
/// the same for Ctrl+letter and Shift+Ctrl+letter, so the modifier state
/// decides which one it is (KEY-01).
pub fn controlChord(letter: u8, state: State) keybindings.Chord {
    const l = if (letter >= 'A' and letter <= 'Z') letter + ('a' - 'A') else letter;
    return .{
        .ctrl = true,
        .shift = state.shift,
        .base = .{ .char = l },
    };
}

/// True when the state says the shift key was held, so a bare control byte
/// is a Shift+Ctrl chord and not a plain Ctrl one.
pub fn shiftHeld(state: State) bool {
    return state.known() and state.shift;
}

// -- tests --

test "a bare control byte is Ctrl+letter without the shift modifier" {
    const chord = controlChord('p', .{});
    try std.testing.expect(chord.ctrl);
    try std.testing.expect(!chord.shift);
    try std.testing.expect(chord.base == .char);
    try std.testing.expectEqual(@as(u8, 'p'), chord.base.char);
}

test "the shift modifier turns it into Shift+Ctrl+letter" {
    const state = State{ .shift = true, .ctrl = true, .source = .physical };
    const chord = controlChord('p', state);
    try std.testing.expect(chord.ctrl);
    try std.testing.expect(chord.shift);
    try std.testing.expectEqual(@as(u8, 'p'), chord.base.char);
}

test "an upper case letter is folded to its lower case base" {
    const chord = controlChord('P', .{});
    try std.testing.expectEqual(@as(u8, 'p'), chord.base.char);
}

test "an unknown state never claims the shift modifier" {
    try std.testing.expect(!shiftHeld(.{}));
    try std.testing.expect(!shiftHeld(.{ .shift = true, .source = .none }));
    try std.testing.expect(shiftHeld(.{ .shift = true, .source = .physical }));
}

test "the modifier read does not crash without a console" {
    const state = read();
    // The state is only meaningful with a console; without one it is empty.
    if (!consoleAttached()) {
        try std.testing.expect(!state.known());
    }
}
