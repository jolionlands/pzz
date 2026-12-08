//! System clipboard access.
//!
//! Windows: the Win32 clipboard API (OpenClipboard / EmptyClipboard /
//! SetClipboardData). No helper process and no PATH dependency, so
//! `/copy` works on a bare Windows Terminal install.
//!
//! POSIX: no native backend - the caller pipes the text to pbcopy, xclip,
//! xsel or wl-copy. `backend()` reports that so the caller can pick the
//! right path instead of guessing.
//!
//! Fail-closed: every failure is reported as an error. A write that did not
//! happen is never reported as a success.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const win = std.os.windows;

pub const Error = error{
    /// The clipboard could not be opened - another application holds it.
    ClipboardBusy,
    /// The clipboard was opened but the data could not be stored.
    ClipboardWriteFailed,
    /// The text is not valid UTF-8 and cannot be encoded as UTF-16.
    InvalidText,
    /// No native clipboard backend on this platform.
    UnsupportedPlatform,
    OutOfMemory,
};

/// The errors `setClipboardData` can return.
///
/// It never writes text, so `InvalidText` is not one of them: the set is
/// narrower than the one the text path uses, and a caller that only puts
/// bytes on the clipboard does not have to handle a text error.
pub const SetDataError = error{
    /// The clipboard could not be opened - another application holds it.
    ClipboardBusy,
    /// The clipboard was opened but the data could not be stored.
    ClipboardWriteFailed,
    /// No native clipboard backend on this platform.
    UnsupportedPlatform,
    OutOfMemory,
};

pub const Backend = enum {
    /// Win32 clipboard API.
    win32,
    /// No native backend; an external tool has to be piped to.
    none,
};

/// The clipboard backend this platform provides.
pub fn backend() Backend {
    return if (builtin.os.tag == .windows) .win32 else .none;
}

/// True when a native (in-process) clipboard backend exists.
pub fn hasNativeBackend() bool {
    return backend() != .none;
}

/// Copy `text` to the system clipboard.
///
/// Errors instead of pretending: the caller must report the failure.
pub fn writeText(alloc: std.mem.Allocator, text: []const u8) Error!void {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    return writeTextWindows(alloc, text);
}

/// Read the clipboard text (CF_UNICODETEXT). Null when the clipboard holds
/// no text.
pub fn readText(alloc: std.mem.Allocator) Error!?[]u8 {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    return readTextWindows(alloc);
}

// ── Win32 ───────────────────────────────────────────────────────────────────

const CF_UNICODETEXT: win.DWORD = 13;
const GMEM_MOVEABLE: win.DWORD = 0x0002;

extern "kernel32" fn OpenClipboard(hWndNewOwner: ?win.HWND) callconv(.winapi) c_int;
extern "kernel32" fn CloseClipboard() callconv(.winapi) c_int;
extern "kernel32" fn EmptyClipboard() callconv(.winapi) c_int;
extern "kernel32" fn SetClipboardData(uFormat: win.DWORD, hMem: win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GetClipboardData(uFormat: win.DWORD) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GlobalAlloc(uFlags: win.DWORD, dwBytes: usize) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GlobalLock(hMem: win.HANDLE) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(hMem: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GlobalFree(hMem: win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GlobalSize(hMem: win.HANDLE) callconv(.winapi) usize;
extern "kernel32" fn Sleep(dwMilliseconds: win.DWORD) callconv(.winapi) void;
extern "kernel32" fn CreateMutexW(attributes: ?*anyopaque, initial_owner: win.BOOL, name: [*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn ReleaseMutex(handle: win.HANDLE) callconv(.winapi) win.BOOL;

/// Open the clipboard, retrying while another application holds it.
pub fn openClipboard() bool {
    // The clipboard is one global resource on the machine: another process can
    // hold it for a while, so the wait is three seconds, not a moment. A paste
    // that gives up after a second fails on a machine where an editor happens
    // to be copying at the same time.
    var attempt: usize = 0;
    while (attempt < 300) : (attempt += 1) {
        if (OpenClipboard(null) != 0) return true;
        Sleep(10);
    }
    return false;
}

pub fn closeClipboard() void {
    _ = CloseClipboard();
}

/// The wait that never gives up.
const wait_infinite: win.DWORD = 0xFFFFFFFF;

/// The lock that keeps two test suites off the clipboard at the same time.
///
/// The clipboard is one machine-wide store. A test that writes a picture to
/// it and reads it back loses the race against another process that writes in
/// between, and no number of retries fixes that. The lock is a named Windows
/// mutex: the first suite in takes it, the others wait for it, and a suite
/// that dies takes it with it.
///
/// This is a test-only tool. The product does not need it: a person copying
/// to the clipboard is not racing with another person.
pub const TestLock = struct {
    handle: win.HANDLE,

    /// Take the lock. Null when there is none to take, which is the case off
    /// Windows.
    pub fn acquire() ?TestLock {
        if (builtin.os.tag != .windows) return null;
        var name_buf: [64]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&name_buf, "Local\\pz-clipboard-test") catch return null;
        name_buf[n] = 0;
        const name_z: [*:0]const u16 = @ptrCast(&name_buf);
        const handle = CreateMutexW(null, win.BOOL.FALSE, name_z) orelse return null;
        if (handle == win.INVALID_HANDLE_VALUE) return null;
        // An abandoned mutex (the owner died) is owned by the waiter, so the
        // wait ends either way.
        _ = WaitForSingleObject(handle, wait_infinite);
        return .{ .handle = handle };
    }

    pub fn release(self: *TestLock) void {
        _ = ReleaseMutex(self.handle);
        win.CloseHandle(self.handle);
    }
};

/// Raw clipboard bytes for a format. The caller must keep the clipboard
/// open while using the returned slice.
pub fn getClipboardData(format: u32) ?[]const u8 {
    const h = GetClipboardData(format);
    if (@as(?*anyopaque, h) == null) return null;
    const size = GlobalSize(h);
    if (size == 0) return null;
    const p = GlobalLock(h) orelse return null;
    defer _ = GlobalUnlock(h);
    const bytes: [*]const u8 = @ptrCast(p);
    return bytes[0..size];
}

/// Put `bytes` on the clipboard in `format`, replacing the clipboard
/// content.
///
/// The inverse of `getClipboardData`: a caller that owns a clipboard format
/// (a CF_DIB bitmap, a PNG blob) can put its bytes on the clipboard, and a
/// test can seed the clipboard instead of asking the machine for one.
pub fn setClipboardData(format: u32, bytes: []const u8) SetDataError!void {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (!openClipboard()) return error.ClipboardBusy;
    defer closeClipboard();

    if (EmptyClipboard() == 0) return error.ClipboardWriteFailed;

    const hmem = GlobalAlloc(GMEM_MOVEABLE, bytes.len);
    if (@as(?*anyopaque, hmem) == null or hmem == win.INVALID_HANDLE_VALUE) return error.ClipboardWriteFailed;
    const locked = GlobalLock(hmem) orelse {
        _ = GlobalFree(hmem);
        return error.ClipboardWriteFailed;
    };
    @memcpy(@as([*]u8, @ptrCast(locked))[0..bytes.len], bytes);
    _ = GlobalUnlock(hmem);

    // On success the system owns the memory; on failure it is still ours.
    if (@as(?*anyopaque, SetClipboardData(format, hmem)) == null) {
        _ = GlobalFree(hmem);
        return error.ClipboardWriteFailed;
    }
}

fn writeTextWindows(alloc: std.mem.Allocator, text: []const u8) Error!void {
    const utf16 = std.unicode.utf8ToUtf16LeAlloc(alloc, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return error.InvalidText,
    };
    defer alloc.free(utf16);

    // CF_UNICODETEXT is a NUL-terminated UTF-16LE string.
    const buf = try alloc.alloc(u16, utf16.len + 1);
    defer alloc.free(buf);
    @memcpy(buf[0..utf16.len], utf16);
    buf[utf16.len] = 0;

    if (!openClipboard()) return error.ClipboardBusy;
    defer closeClipboard();

    if (EmptyClipboard() == 0) return error.ClipboardWriteFailed;

    const bytes = buf.len * 2;
    const hmem = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (@as(?*anyopaque, hmem) == null or hmem == win.INVALID_HANDLE_VALUE) return error.ClipboardWriteFailed;
    const locked = GlobalLock(hmem) orelse {
        _ = GlobalFree(hmem);
        return error.ClipboardWriteFailed;
    };
    @memcpy(@as([*]u8, @ptrCast(locked))[0..bytes], std.mem.sliceAsBytes(buf));
    _ = GlobalUnlock(hmem);

    // On success the system owns the memory; on failure it is still ours.
    if (@as(?*anyopaque, SetClipboardData(CF_UNICODETEXT, hmem)) == null) {
        _ = GlobalFree(hmem);
        return error.ClipboardWriteFailed;
    }
}

fn readTextWindows(alloc: std.mem.Allocator) Error!?[]u8 {
    if (!openClipboard()) return error.ClipboardBusy;
    defer closeClipboard();

    const raw = getClipboardData(CF_UNICODETEXT) orelse return null;
    if (raw.len % 2 != 0) return error.InvalidText;
    // The clipboard bytes are unaligned, so decode them by hand.
    const count = raw.len / 2;
    const u16s = try alloc.alloc(u16, count);
    defer alloc.free(u16s);
    for (u16s, 0..) |*dst, i| {
        dst.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
    }
    const len = std.mem.indexOfScalar(u16, u16s, 0) orelse u16s.len;
    return std.unicode.utf16LeToUtf8Alloc(alloc, u16s[0..len]) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidText,
    };
}

// ── Tests ──────────────────────────────────────────────────────────────────

test "backend is win32 on windows and none elsewhere" {
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqual(Backend.win32, backend());
        try std.testing.expect(hasNativeBackend());
    } else {
        try std.testing.expectEqual(Backend.none, backend());
        try std.testing.expect(!hasNativeBackend());
    }
}

/// Write the text to the clipboard and read it back, until the machine
/// gives back the text that was written.
///
/// The clipboard is one machine-wide store: another process can hold it, and
/// another process can put something else on it between the write and the
/// read. A round trip that comes back with somebody else's text is not a
/// failure of the clipboard, it is contention, so the round trip is retried.
/// The wait is six seconds: the clipboard is machine-wide, and a machine that
/// is busy with it is not broken.
fn writeTextRoundTrip(alloc: std.mem.Allocator, text: []const u8) !?[]u8 {
    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        writeText(alloc, text) catch |err| {
            if (err != error.ClipboardBusy) return err;
            iog.sleepNs(100 * std.time.ns_per_ms) catch {};
            continue;
        };
        var back: ?[]u8 = null;
        if (readText(alloc)) |b| {
            back = b;
        } else |err| {
            if (err != error.ClipboardBusy) return err;
        }
        if (back) |b| {
            if (std.mem.eql(u8, b, text)) return b;
            alloc.free(b);
        }
        iog.sleepNs(100 * std.time.ns_per_ms) catch {};
    }
    return error.TestUnexpectedResult;
}

test "writeText round-trips through the windows clipboard" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    // The clipboard is machine-wide: one suite at a time touches it.
    var lock = TestLock.acquire();
    defer if (lock) |*l| l.release();

    const alloc = std.testing.allocator;
    const text = "pz clipboard round-trip \xE2\x9C\x93";
    // The Windows clipboard is one machine-wide store: another process can
    // hold it, and another process can put something else on it between the
    // write and the read. The round trip waits for the machine to give back
    // the text this test wrote.
    const back = (try writeTextRoundTrip(alloc, text)) orelse return error.TestUnexpectedResult;
    defer alloc.free(back);
    try std.testing.expectEqualStrings(text, back);
}

test "writeText reports invalid utf-8 instead of writing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidText, writeText(alloc, &[_]u8{0xff, 0xfe}));
}
