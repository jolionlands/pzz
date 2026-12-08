//! Cross-platform environment lookup.
//!
//! zig 0.17 removed std.posix.getenv / std.process.getenvW / getEnvVarOwned;
//! environment access now goes through std.process.Environ, which needs an
//! environ block. pz links libc on every target, so POSIX reads the libc
//! `environ` global directly (zero-copy, same semantics as the old
//! std.posix.getenv) and Windows reads the PEB block via Environ.getWindows.

const std = @import("std");
const builtin = @import("builtin");

/// WTF-16 key literals are comptime; the scratch a value is copied into is
/// per-thread so concurrent probes (version-check thread vs UI thread) cannot
/// race.
threadlocal var key_buf: [256]u16 = undefined;

/// The scratch a borrowed read copies a Windows value into.
///
/// A borrowed read does not allocate the value for its caller: the bytes live
/// in this scratch, and the next read on the same thread overwrites them. Two
/// consequences follow, and both are real on Windows while neither is visible
/// on POSIX (where a value is the process's own memory):
///
/// * two reads in one expression hand out the same bytes, so
///   `.{ .a = get("A"), .b = get("B") }` leaves `a` holding B's value;
/// * a value longer than the inline kilobyte is copied into a grown buffer
///   (`reserve`), so a Windows `PATH`, a deployment map or a long key is kept
///   whole instead of reading as unset.
///
/// The rule lives in one named type so that a test on any host can drive both
/// halves of it (`ENV-WIN` below), and so `plugin.WindowsEnv` (the test double
/// of the Windows read) can name the same size.
const Scratch = struct {
    /// The bytes a value is copied into when it fits.
    pub const small_len = 1024;

    small: [small_len]u8 = undefined,
    /// The buffer a value that did not fit `small` lives in.
    grow: []u8 = &.{},

    fn bytes(self: *Scratch) []u8 {
        return if (self.grow.len != 0) self.grow else &self.small;
    }

    /// Storage for `len` bytes: `small` while the value fits it, and a
    /// page-allocated buffer grown to the value otherwise.
    ///
    /// The growth is what keeps a Windows `PATH` (routinely several kilobytes),
    /// a deployment map or a long key from reading as unset. A buffer that is
    /// replaced is not freed: a caller that held a slice across this read gets
    /// the bytes the contract forbids it to hold - the earlier value - instead
    /// of freed memory. A thread grows its scratch a few times at most, and the
    /// pages live as long as the thread does.
    fn reserve(self: *Scratch, len: usize) ?[]u8 {
        if (len > self.bytes().len) {
            const grown = std.heap.page_allocator.alloc(u8, len) catch return null;
            self.grow = grown;
        }
        return self.bytes()[0..len];
    }

    /// The borrowed read's rule: `units` (UTF-16, the way the Windows block
    /// holds a value) as UTF-8 in the scratch. Null when the units are not
    /// UTF-16 or the scratch has no room for them. A second call overwrites the
    /// bytes the first one returned.
    fn put(self: *Scratch, units: []const u16) ?[]const u8 {
        const buf = self.reserve(utf8Len(units)) orelse return null;
        const n = utf16ToUtf8Bounded(buf, units) orelse return null;
        return buf[0..n];
    }

    /// Whether `value` is storage this scratch hands out. The tests use it to
    /// tell a borrowed read from an owned one.
    fn owns(self: *const Scratch, value: []const u8) bool {
        const start = @intFromPtr(value.ptr);
        const small_start = @intFromPtr(&self.small);
        if (start >= small_start and start < small_start + self.small.len) return true;
        if (self.grow.len == 0) return false;
        const grow_start = @intFromPtr(self.grow.ptr);
        return start >= grow_start and start < grow_start + self.grow.len;
    }
};

/// The scratch a `getenv` value is copied into: one per name, per thread.
///
/// The name is comptime, so the container below is instantiated once for each
/// name and the thread-local inside it belongs to that name alone. Two names
/// read in one expression therefore keep their own bytes, which matters where a
/// struct literal reads several (`image.currentFacts` reads six, and
/// `AZURE_OPENAI_*` four).
fn getenvScratch(comptime key: []const u8) *Scratch {
    const Names = struct {
        /// What makes this container the one for `key`: the type depends on
        /// the name through it.
        const name = key;
        threadlocal var scratch: Scratch = .{};
    };
    _ = Names.name;
    return &Names.scratch;
}

/// The process environment block: PEB-global on Windows, libc `environ`
/// elsewhere (pz links libc on all supported targets).
fn current() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    var n: usize = 0;
    while (std.c.environ[n] != null) : (n += 1) {}
    return .{ .block = .{ .slice = @ptrCast(std.c.environ[0..n :null]) } };
}

/// Returns the environment value as UTF-8, or null when unset.
///
/// Windows: the value is copied into a threadlocal scratch that belongs to this
/// name, so two names read in one expression keep their own bytes. A later read
/// of the same name overwrites it, and the scratch grows to a value longer than
/// its kilobyte. POSIX returns the zero-copy process-environment slice.
pub fn getenv(comptime key: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        const key_w = comptime std.unicode.utf8ToUtf16LeStringLiteral(key);
        const val_w = std.process.Environ.getWindows(current(), key_w) orelse return null;
        return getenvScratch(key).put(val_w);
    }
    const val = std.process.Environ.getPosix(current(), key) orelse return null;
    return val; // [:0]const u8 coerces to []const u8, zero-copy
}

/// Runtime-key owned lookup (replaces std.process.getEnvVarOwned).
/// Caller owns the returned memory. Missing variable -> null (not an error),
/// matching the old catch-mapping at every former getEnvVarOwned call site.
pub fn getOwned(gpa: std.mem.Allocator, key: []const u8) error{OutOfMemory}!?[]u8 {
    const val = std.process.Environ.getAlloc(current(), gpa, key) catch |err| switch (err) {
        error.EnvironmentVariableMissing, error.InvalidWtf8 => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return val;
}

/// Per-thread buffers for `lookup`: the NUL-terminated UTF-16 name that Windows
/// wants, and the scratch the UTF-8 value is copied into. Kept apart from
/// getenv's scratch.
threadlocal var lookup_key_buf: [256:0]u16 = undefined;
threadlocal var lookup_scratch: Scratch = .{};

/// Lookup for a variable whose name arrives at run time, such as the name in a
/// models.json `$VAR` apiKey reference. Same contract as getenv: null when
/// unset. It reads the process environment in place and never allocates;
/// Environ.getAlloc is not used because it copies the whole environment into
/// the allocator first. The value is valid until the next lookup on this
/// thread, so a caller that holds it across another lookup copies it
/// (`lookupOwned`): two lookups in one expression hand out the same bytes. The
/// scratch grows to a value longer than its kilobyte, so a Windows `PATH` or a
/// long key is not lost. A name that is not UTF-8 or too long for the key
/// buffer, and a value that is not UTF-8, read as unset, so the caller fails
/// closed rather than use part of it.
pub fn lookup(key: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        // UTF-16 never has more units than the UTF-8 has bytes, so a name that
        // fits the buffer in bytes always fits in units.
        if (key.len >= lookup_key_buf.len) return null;
        const n = std.unicode.utf8ToUtf16Le(&lookup_key_buf, key) catch return null;
        lookup_key_buf[n] = 0;
        const val_w = std.process.Environ.getWindows(current(), &lookup_key_buf) orelse return null;
        return lookup_scratch.put(val_w);
    }
    const val = std.process.Environ.getPosix(current(), key) orelse return null;
    return val;
}

/// The value of the variable `key` as an owned UTF-8 string, or null when the
/// variable is unset.
///
/// Unlike `lookup`, the value does not live in a thread-local buffer: it is
/// copied into the caller's allocator. Two lookups therefore never overwrite
/// each other, which is what a site that holds one value across another read
/// needs. The caller owns the returned bytes.
pub fn lookupOwned(gpa: std.mem.Allocator, key: []const u8) error{OutOfMemory}!?[]u8 {
    if (builtin.os.tag == .windows) {
        // UTF-16 never has more units than the UTF-8 has bytes, so a name that
        // fits the buffer in bytes always fits in units.
        if (key.len >= lookup_key_buf.len) return null;
        const n = std.unicode.utf8ToUtf16Le(&lookup_key_buf, key) catch return null;
        lookup_key_buf[n] = 0;
        const val_w = std.process.Environ.getWindows(current(), &lookup_key_buf) orelse return null;
        return utf16ToUtf8Owned(gpa, val_w);
    }
    const val = std.process.Environ.getPosix(current(), key) orelse return null;
    return try gpa.dupe(u8, val);
}

/// The UTF-8 form of the UTF-16 `units`, owned by the caller. Null when the
/// units are not valid UTF-16.
fn utf16ToUtf8Owned(gpa: std.mem.Allocator, units: []const u16) error{OutOfMemory}!?[]u8 {
    // The UTF-8 form of a valid UTF-16 value is exactly `utf8Len` bytes, so
    // the buffer is big enough for it.
    const buf = try gpa.alloc(u8, utf8Len(units));
    const written = std.unicode.utf16LeToUtf8(buf, units) catch {
        gpa.free(buf);
        return null;
    };
    return buf[0..written];
}

/// Encodes UTF-16LE `units` as UTF-8 into `buf` and returns the byte count. Null
/// when the units are not valid UTF-16, or when the UTF-8 would not fit `buf`.
/// The bound is in bytes: a BMP unit takes 1 to 3 bytes, and a surrogate pair
/// takes 4 bytes for two units, so the unit count alone says nothing about fit.
fn utf16ToUtf8Bounded(buf: []u8, units: []const u16) ?usize {
    if (utf8Len(units) > buf.len) return null;
    return std.unicode.utf16LeToUtf8(buf, units) catch null;
}

/// The UTF-8 bytes `units` encode to, counted without writing anything.
fn utf8Len(units: []const u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        const u = units[i];
        if (u < 0x80) {
            n += 1;
        } else if (u < 0x800) {
            n += 2;
        } else if (u >= 0xD800 and u <= 0xDBFF and i + 1 < units.len and
            units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF)
        {
            n += 4;
            i += 1;
        } else {
            n += 3;
        }
    }
    return n;
}

test "lookup reads a variable named at run time and reports an unset one as null" {
    // COMSPEC (Windows) and HOME (POSIX) are short, and set wherever these run.
    const probe = if (builtin.os.tag == .windows) "COMSPEC" else "HOME";
    try std.testing.expect(lookup(probe) != null);
    try std.testing.expect(lookup("PZ_LOOKUP_TEST_UNSET_VARIABLE") == null);

    // The value must equal the copy that getOwned makes independently.
    const owned = try getOwned(std.testing.allocator, probe);
    defer if (owned) |o| std.testing.allocator.free(o);
    try std.testing.expectEqualStrings(owned orelse return error.TestUnexpectedResult, lookup(probe).?);
}

test "lookup reads a name longer than its buffer as unset" {
    var long_buf: [300]u8 = undefined;
    @memset(&long_buf, 'X');
    const long_name: []const u8 = &long_buf;
    try std.testing.expect(lookup(long_name) == null);
}

test "lookupOwned returns bytes of its own, not the thread-local buffer" {
    const alloc = std.testing.allocator;
    // COMSPEC (Windows) and HOME (POSIX) are short, and set wherever these run.
    const probe = if (builtin.os.tag == .windows) "COMSPEC" else "HOME";
    const owned = (try lookupOwned(alloc, probe)) orelse return error.TestUnexpectedResult;
    defer alloc.free(owned);
    try std.testing.expect(owned.len != 0);

    // The value is the one the environment holds.
    const reference = (try getOwned(alloc, probe)) orelse return error.TestUnexpectedResult;
    defer alloc.free(reference);
    try std.testing.expectEqualStrings(reference, owned);

    // The bytes belong to the caller: they are not in the scratch that
    // `lookup` hands out and that the next lookup overwrites.
    try std.testing.expect(!lookup_scratch.owns(owned));
}

test "lookupOwned keeps a value longer than the lookup buffer" {
    const alloc = std.testing.allocator;
    // 2000 units are 2000 UTF-8 bytes: more than the kilobyte the
    // thread-local buffer of `lookup` holds, which reads such a value as
    // unset.
    var units: [2000]u16 = undefined;
    @memset(&units, 'x');
    const owned = (try utf16ToUtf8Owned(alloc, &units)) orelse return error.TestUnexpectedResult;
    defer alloc.free(owned);
    try std.testing.expectEqual(@as(usize, 2000), owned.len);

    // An unpaired surrogate is not UTF-16, so it reads as unset.
    try std.testing.expectEqual(@as(?[]u8, null), try utf16ToUtf8Owned(alloc, &[_]u16{0xDC00}));
}

test "utf16ToUtf8Bounded bounds the UTF-8 bytes, not the UTF-16 units" {
    var buf: [1024]u8 = undefined;

    // 300 CJK units are 900 UTF-8 bytes, which fit.
    var fits: [300]u16 = undefined;
    @memset(&fits, 0x4E00);
    const n = utf16ToUtf8Bounded(&buf, &fits) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 900), n);

    // 400 CJK units are 1200 bytes. That is under the 512-unit bound the old
    // code used, and it must read as unset rather than overflow buf.
    var too_long: [400]u16 = undefined;
    @memset(&too_long, 0x4E00);
    try std.testing.expectEqual(@as(?usize, null), utf16ToUtf8Bounded(&buf, &too_long));

    // A surrogate pair is two units for four bytes: 256 pairs fill 1024 exactly.
    var pairs_fit: [512]u16 = undefined;
    for (&pairs_fit, 0..) |*u, i| u.* = if (i % 2 == 0) 0xD83D else 0xDE00;
    try std.testing.expectEqual(@as(?usize, 1024), utf16ToUtf8Bounded(&buf, &pairs_fit));
    var pairs_over: [514]u16 = undefined;
    for (&pairs_over, 0..) |*u, i| u.* = if (i % 2 == 0) 0xD83D else 0xDE00;
    try std.testing.expectEqual(@as(?usize, null), utf16ToUtf8Bounded(&buf, &pairs_over));

    // An unpaired surrogate is not UTF-16, so it reads as unset.
    try std.testing.expectEqual(@as(?usize, null), utf16ToUtf8Bounded(&buf, &[_]u16{0xDC00}));
}

// ---------------------------------------------------------------------------
// ENV-WIN: the Windows borrowed read's two rules, driven on any host.
//
// On Windows `getenv`/`lookup` copy the value into a per-thread scratch and
// hand out a slice of it; on POSIX they return the process's own environment
// memory, so neither rule below is observable in an ordinary Linux run. The
// tests drive `Scratch` - the type the Windows path itself uses - so a host
// without the Windows block still sees the rule a fix has to keep.
// ---------------------------------------------------------------------------

test "ENV-WIN: a borrowed read keeps a value longer than its kilobyte" {
    // A Windows PATH is routinely several kilobytes, and a deployment map, a
    // key or a token can be longer than the kilobyte the borrowed read copies
    // into. A value that does not fit used to read as unset, which is why the
    // scratch grows to the value.
    var scratch: Scratch = .{};
    var units: [2000]u16 = undefined;
    @memset(&units, 'x');
    const value = scratch.put(&units) orelse return error.TestUnexpectedResult;
    const want: [2000]u8 = @splat('x');
    try std.testing.expectEqualSlices(u8, &want, value);
}

test "ENV-WIN: a borrowed read keeps a value whose UTF-8 form is longer than its units" {
    // The bound is in UTF-8 bytes, not in UTF-16 units: 400 CJK units are
    // 1200 bytes, which is what a kilobyte scratch cannot hold even though the
    // unit count is small.
    var scratch: Scratch = .{};
    var units: [400]u16 = undefined;
    @memset(&units, 0x4E00);
    const value = scratch.put(&units) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1200), value.len);

    // 1000 CJK units are 3000 bytes, a Windows PATH's order of magnitude.
    var big: [1000]u16 = undefined;
    @memset(&big, 0x4E00);
    try std.testing.expectEqual(@as(usize, 3000), scratch.put(&big).?.len);
}

test "ENV-WIN: two borrowed reads in one expression share their bytes" {
    // This is the rule that makes `.{ .a = get("A"), .b = get("B") }` leave `a`
    // holding B's value. It is why a site that holds a value across another
    // read copies it, and it is the aliasing `plugin.WindowsEnv` reproduces in
    // the tests of those sites.
    var scratch: Scratch = .{};
    const first = scratch.put(&[_]u16{ 'X', 'A' }).?;
    const second = scratch.put(&[_]u16{ 'P', 'A', 'T', 'H' }).?;
    try std.testing.expect(@intFromPtr(first.ptr) == @intFromPtr(second.ptr));
    // The first value's two bytes are now the first two bytes of the second:
    // it holds "PA", the beginning of "PATH", not "XA".
    try std.testing.expectEqualStrings("PA", first);
    try std.testing.expectEqualStrings("PATH", second);

    // An owned read copies, so a later read cannot change it.
    const alloc = std.testing.allocator;
    const owned = (try utf16ToUtf8Owned(alloc, &[_]u16{ 'X', 'A' })) orelse return error.TestUnexpectedResult;
    defer alloc.free(owned);
    _ = scratch.put(&[_]u16{ 'P', 'A', 'T', 'H' });
    try std.testing.expectEqualStrings("XA", owned);
    try std.testing.expect(!scratch.owns(owned));
}

test "ENV-WIN: every getenv name has its own scratch" {
    // `getenv` takes a comptime name, so each name can own a scratch. Before
    // that, six `getenv` calls in one struct literal (`image.currentFacts`)
    // all held the same bytes on Windows.
    const a = getenvScratch("PZ_ENV_WIN_A");
    const b = getenvScratch("PZ_ENV_WIN_B");
    try std.testing.expect(@intFromPtr(a) != @intFromPtr(b));
    try std.testing.expect(@intFromPtr(a) == @intFromPtr(getenvScratch("PZ_ENV_WIN_A")));

    // Two names read in one expression keep both of their values.
    const first = a.put(&[_]u16{ 'W', 'T', '_', 'S' }).?;
    const second = b.put(&[_]u16{ 'T', 'E', 'R', 'M' }).?;
    try std.testing.expectEqualStrings("WT_S", first);
    try std.testing.expectEqualStrings("TERM", second);
}
