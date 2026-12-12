//! CORE-B: helpers the Pi-profile `read`, `write`, `edit` and `bash` share. Everything here is a port of
//! the installed Pi 0.85.1 `dist/core/tools` and `dist/utils` code; the doc comment of each function
//! names the file and function it follows.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const jstext = @import("../jstext.zig");
const pi_args = @import("pi_args.zig");
const todo_input = @import("todo_input.zig");
const path_alloc = @import("path_alloc.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const is_windows = builtin.os.tag == .windows;

/// The largest file `edit` holds in memory in a Pi profile run. Pi has no limit short of the memory
/// of a JavaScript string; pz refuses a larger file with `TooLarge`.
pub const max_file_bytes: usize = 128 * 1024 * 1024;

/// Node fs/process UTF-8 encoding: replace lone JS units, combine adjacent
/// surrogate pairs. Measure first; path-sized buffers must never grow/remap.
/// Content/commands retain the preceding unbounded (not 1MiB) helper contract.
pub fn hostText(alloc: Allocator, text: []const u8) error{ OutOfMemory, InvalidArgs }![]u8 {
    if (!std.unicode.wtf8ValidateSlice(text)) return error.InvalidArgs;
    var size: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const cp = try hostCodepoint(text, &at);
        const n = std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidArgs;
        size = std.math.add(usize, size, n) catch return error.InvalidArgs;
    }
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    at = 0;
    var written: usize = 0;
    while (at < text.len) {
        const cp = try hostCodepoint(text, &at);
        written += std.unicode.utf8Encode(cp, out[written..]) catch return error.InvalidArgs;
    }
    std.debug.assert(written == size);
    return out;
}

fn hostCodepoint(text: []const u8, at: *usize) error{InvalidArgs}!u21 {
    const n = std.unicode.utf8ByteSequenceLength(text[at.*]) catch return error.InvalidArgs;
    if (n > text.len - at.*) return error.InvalidArgs;
    const cp = std.unicode.wtf8Decode(text[at.*..][0..n]) catch return error.InvalidArgs;
    at.* += n;
    if (cp >= 0xd800 and cp <= 0xdbff) {
        if (text.len - at.* >= 3 and text[at.*] == 0xed and text[at.* + 1] >= 0xb0 and text[at.* + 1] <= 0xbf) {
            const low = std.unicode.wtf8Decode(text[at.*..][0..3]) catch return error.InvalidArgs;
            at.* += 3;
            return 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
        }
        return 0xfffd;
    }
    return if (cp >= 0xdc00 and cp <= 0xdfff) 0xfffd else cp;
}

/// NUL is valid file content/stdin, but cannot name a host file or argv item.
pub fn hostPath(alloc: Allocator, text: []const u8) error{ OutOfMemory, InvalidArgs }![]u8 {
    if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidArgs;
    return hostText(alloc, text);
}

/// Node v25.9 internal/errors ERR_INVALID_ARG_VALUE for a string containing
/// NUL. Its inspected display is bounded to 128 UTF-16 units, not bytes.
pub fn nulError(alloc: Allocator, name: []const u8, text: []const u8) error{ OutOfMemory, InvalidArgs }![]u8 {
    const shown = try inspectedArgument(alloc, text);
    defer alloc.free(shown);
    return std.fmt.allocPrint(alloc, "The argument '{s}' must be a string{s} without null bytes. Received {s}", .{
        name, if (std.mem.eql(u8, name, "path")) ", Uint8Array, or URL" else "", shown,
    });
}

fn textUnits(text: []const u8) usize {
    var count: usize = 0;
    for (text) |b| if (b & 0xc0 != 0x80) {
        count += if (b >= 0xf0) @as(usize, 2) else 1;
    };
    return count;
}

fn inspectedArgument(alloc: Allocator, text: []const u8) error{ OutOfMemory, InvalidArgs }![]u8 {
    if (!std.unicode.wtf8ValidateSlice(text)) return error.InvalidArgs;
    // Inspect's own maxStringLength prefix can change quote selection and can
    // split a pair. Only this small prefix is materialized for error display.
    var at: usize = 0;
    var count: usize = 0;
    while (at < text.len and count < 10001) {
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.InvalidArgs;
        count += if (n == 4) @as(usize, 2) else 1;
        at += n;
    }
    const prefix = jstext.utf16Prefix(alloc, text[0..at], 10000) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidValue, error.InvalidDigits, error.InputLimit, error.OutputLimit, error.CannotConvertToPrimitive => return error.InvalidArgs,
    };
    defer alloc.free(prefix);
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    const split_lines = textUnits(prefix) > 76;
    var start: usize = 0;
    while (true) {
        const end = if (split_lines) (if (std.mem.indexOfScalarPos(u8, prefix, start, '\n')) |i| i + 1 else prefix.len) else prefix.len;
        if (start != 0) output.writer.writeAll(" +\n  ") catch return error.OutOfMemory;
        escapeInspected(&output.writer, prefix[start..end]) catch return error.OutOfMemory;
        start = end;
        if (start == prefix.len) break;
    }
    if (textUnits(output.written()) <= 128) return output.toOwnedSlice();
    const bounded = jstext.utf16Prefix(alloc, output.written(), 128) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidValue, error.InvalidDigits, error.InputLimit, error.OutputLimit, error.CannotConvertToPrimitive => return error.InvalidArgs,
    };
    defer alloc.free(bounded);
    return std.mem.concat(alloc, u8, &.{ bounded, "..." });
}

fn escapeInspected(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const quote: u8 = if (std.mem.indexOfScalar(u8, text, '\'') == null) '\'' else if (std.mem.indexOfScalar(u8, text, '"') == null) '"' else if (std.mem.indexOfScalar(u8, text, '`') == null and std.mem.indexOf(u8, text, "${") == null) '`' else '\'';
    try w.writeByte(quote);
    const hex = "0123456789ABCDEF";
    var at: usize = 0;
    while (at < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.WriteFailed;
        const cp = std.unicode.wtf8Decode(text[at..][0..n]) catch return error.WriteFailed;
        if (cp == quote or cp == '\\') {
            try w.writeByte('\\');
            try w.writeByte(@intCast(cp));
        } else if (cp == 8 or cp == 9 or cp == 10 or cp == 12 or cp == 13) {
            try w.writeByte('\\');
            try w.writeByte(switch (cp) {
                8 => 'b',
                9 => 't',
                10 => 'n',
                12 => 'f',
                13 => 'r',
                else => ' ',
            });
        } else if (cp < 32 or (cp >= 127 and cp < 160)) {
            try w.writeAll("\\x");
            try w.writeByte(hex[cp >> 4]);
            try w.writeByte(hex[cp & 15]);
        } else if (cp >= 0xd800 and cp <= 0xdfff) {
            try w.print("\\u{x:0>4}", .{cp});
        } else try w.writeAll(text[at..][0..n]);
        at += n;
    }
    try w.writeByte(quote);
}

// ---------------------------------------------------------------------------------------------
// Paths (dist/utils/paths.js, dist/core/tools/path-utils.js)
// ---------------------------------------------------------------------------------------------

/// Byte length of the UTF-8 form of one of `[\u00A0\u2000-\u200A\u202F\u205F\u3000]` at `s[i..]`, else 0.
fn unicodeSpaceLen(s: []const u8, i: usize) usize {
    const rest = s[i..];
    if (rest.len >= 2 and rest[0] == 0xC2 and rest[1] == 0xA0) return 2;
    if (rest.len >= 3 and rest[0] == 0xE2 and rest[1] == 0x80 and ((rest[2] >= 0x80 and rest[2] <= 0x8A) or rest[2] == 0xAF)) return 3;
    if (rest.len >= 3 and rest[0] == 0xE2 and rest[1] == 0x81 and rest[2] == 0x9F) return 3;
    if (rest.len >= 3 and rest[0] == 0xE3 and rest[1] == 0x80 and rest[2] == 0x80) return 3;
    return 0;
}

/// A JavaScript regexp `.` does not match these: LF, CR, U+2028, U+2029.
fn hasLineTerminator(s: []const u8) bool {
    if (std.mem.indexOfAny(u8, s, "\n\r") != null) return true;
    return std.mem.indexOf(u8, s, "\xE2\x80\xA8") != null or std.mem.indexOf(u8, s, "\xE2\x80\xA9") != null;
}

/// `normalizeWindowsShellPath`: a Git Bash, MSYS, Cygwin or WSL drive path (`/c/x`, `/mnt/c/x`,
/// `/cygdrive/c/x`) as the Windows path the native APIs take. Null when the input is not one.
fn msysToWindows(alloc: Allocator, p: []const u8) Allocator.Error!?[]u8 {
    if (p.len == 0 or p[0] != '/' or std.mem.startsWith(u8, p, "//") or std.mem.indexOfScalar(u8, p, '\\') != null) return null;
    const rest = p[1..];
    var tail: []const u8 = rest;
    var matched = false;
    // `(?:mnt\/|cygdrive\/)?` first, then without it.
    const prefixes = [_][]const u8{ "mnt/", "cygdrive/" };
    for (prefixes) |prefix| {
        if (rest.len >= prefix.len and std.ascii.eqlIgnoreCase(rest[0..prefix.len], prefix)) {
            const after = rest[prefix.len..];
            if (driveRest(after)) {
                tail = after;
                matched = true;
                break;
            }
        }
    }
    if (!matched) {
        if (!driveRest(rest)) return null;
        tail = rest;
    }
    const suffix: []const u8 = if (tail.len > 1) tail[2..] else "";
    if (hasLineTerminator(suffix)) return null;
    const size = std.math.add(usize, suffix.len, 3) catch return error.OutOfMemory;
    const out = try alloc.alloc(u8, size);
    out[0] = std.ascii.toUpper(tail[0]);
    out[1] = ':';
    out[2] = '\\';
    for (suffix, out[3..]) |c, *dest| dest.* = if (c == '/') '\\' else c;
    return out;
}

/// `([a-z])(?:\/(.*))?$` over `s` (case-insensitive).
fn driveRest(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    return s.len == 1 or s[1] == '/';
}

pub const NormalizeOpts = struct {
    trim: bool = false,
    expand_tilde: bool = true,
    /// `normalizeUnicodeSpaces`
    unicode_spaces: bool = false,
    /// `stripAtPrefix`
    strip_at: bool = false,
    /// `os.homedir()`; null leaves `~` alone.
    home: ?[]const u8 = null,
};

pub const NormalizeErr = @import("file_url.zig").Err;

/// `normalizePath` of dist/utils/paths.js:58-82, including fileURLToPath.
pub fn normalizePath(alloc: Allocator, raw: []const u8, opts: NormalizeOpts) NormalizeErr![]u8 {
    if (raw.len > 1 << 20) return error.TooLarge;
    const input = if (opts.trim) jstext.trim(raw) else raw;
    var size = input.len;
    if (opts.unicode_spaces) {
        var i: usize = 0;
        while (i < input.len) {
            const n = unicodeSpaceLen(input, i);
            if (n != 0) size -= n - 1;
            i += @max(n, 1);
        }
    }
    const cur = try alloc.alloc(u8, size);
    defer alloc.free(cur);
    var i: usize = 0;
    var written: usize = 0;
    while (i < input.len) {
        const n = if (opts.unicode_spaces) unicodeSpaceLen(input, i) else 0;
        cur[written] = if (n != 0) ' ' else input[i];
        written += 1;
        i += @max(n, 1);
    }
    std.debug.assert(written == size);
    var text: []const u8 = cur;
    if (opts.strip_at and text.len > 0 and text[0] == '@') text = text[1..];
    if (is_windows) {
        if (try msysToWindows(alloc, text)) |converted| {
            return converted;
        }
    }
    if (if (opts.expand_tilde) opts.home else null) |home| {
        if (std.mem.eql(u8, text, "~")) {
            const out = try alloc.dupe(u8, home);
            return out;
        }
        if (std.mem.startsWith(u8, text, "~/") or (is_windows and std.mem.startsWith(u8, text, "~\\"))) {
            // Node join does not discard home when slice(2) starts in '/'.
            const joined = try std.fs.path.join(alloc, &.{ home, text[2..] });
            defer alloc.free(joined);
            const resolved = try path_alloc.resolve(alloc, &.{joined}, is_windows);
            defer alloc.free(resolved);
            var out = try nodeSpelling(alloc, resolved, joined, home);
            errdefer alloc.free(out);
            if (joined.len != 0 and std.fs.path.isSep(joined[joined.len - 1]) and out.len > 1 and !std.fs.path.isSep(out[out.len - 1])) {
                const trailing = try std.fmt.allocPrint(alloc, "{s}{c}", .{ out, std.fs.path.sep });
                alloc.free(out);
                out = trailing;
            }
            return out;
        }
    }
    if (std.mem.startsWith(u8, text, "file://")) {
        const out = try @import("file_url.zig").toPath(alloc, text, is_windows);
        return out;
    }
    return alloc.dupe(u8, text);
}

/// Where a path argument points: `abs` is Node's `path.resolve(cwd, normalizePath(path))`, the text of
/// Pi's error messages; `open` is what pz's path policy is asked to open (relative to the working
/// directory when `abs` is inside it, else `abs`, which the policy refuses).
pub const Target = struct {
    abs: []u8,
    open: []const u8,
    /// The storage of `open` when it is not `abs` itself or the root marker.
    open_buf: ?[]u8 = null,
    /// `abs` is the working directory itself, which is a directory for every tool.
    is_root: bool = false,

    pub fn deinit(self: Target, alloc: Allocator) void {
        if (self.open_buf) |buf| alloc.free(buf);
        alloc.free(self.abs);
    }
};

pub const TargetErr = error{ OutOfMemory, NoCwd, UnsupportedFileUrlAuthority };

/// The target of a call. The loop has usually resolved the path already (`resolved_abs` is Node's absolute
/// path and `path` what the tool opens); a call that reaches a tool without that is resolved here.
pub fn targetOf(alloc: Allocator, path: []const u8, resolved_abs: ?[]const u8, cwd: []const u8, home: ?[]const u8) TargetErr!Target {
    if (resolved_abs) |abs| return .{ .abs = try alloc.dupe(u8, abs), .open = path, .is_root = std.mem.eql(u8, path, root_marker) };
    return target(alloc, path, cwd, home);
}

/// `os.homedir()`: the profile directory of the user. Null when the environment names none.
fn envHome(alloc: Allocator) Allocator.Error!?[]u8 {
    var env = iog.environMap(alloc) catch return error.OutOfMemory;
    defer env.deinit();
    const value = envGet(&env, if (is_windows) "USERPROFILE" else "HOME") orelse return null;
    if (value.len == 0) return null;
    return try alloc.dupe(u8, value);
}

/// `resolveToCwd(filePath, cwd)` of dist/core/tools/path-utils.js.
pub fn target(alloc: Allocator, raw: []const u8, cwd: []const u8, home_in: ?[]const u8) TargetErr!Target {
    // `~` needs the home directory; the environment is read only for a path that has one.
    const wants_home = home_in == null and (std.mem.startsWith(u8, raw, "~") or std.mem.startsWith(u8, std.mem.trimStart(u8, raw, "@"), "~"));
    const own_home: ?[]u8 = if (wants_home) try envHome(alloc) else null;
    defer if (own_home) |text| alloc.free(text);
    const home = home_in orelse own_home;
    // A call that carries no working directory runs in the process's.
    const own_cwd: ?[]u8 = if (cwd.len == 0) (iog.realpathAlloc(alloc, iog.cwd(), ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoCwd,
    }) else null;
    defer if (own_cwd) |text| alloc.free(text);
    const base = normalizePath(alloc, own_cwd orelse cwd, .{ .home = home }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedFileUrlAuthority => return error.UnsupportedFileUrlAuthority,
        error.InvalidFileUrl, error.TooLarge => return error.NoCwd,
    };
    defer alloc.free(base);
    const input = normalizePath(alloc, raw, .{ .unicode_spaces = true, .strip_at = true, .home = home }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedFileUrlAuthority => return error.UnsupportedFileUrlAuthority,
        error.InvalidFileUrl, error.TooLarge => return error.NoCwd,
    };
    defer alloc.free(input);
    const resolved = try path_alloc.resolve(alloc, &.{ base, input }, is_windows);
    const abs = nodeSpelling(alloc, resolved, input, base) catch |err| {
        alloc.free(resolved);
        return err;
    };
    alloc.free(resolved);
    errdefer alloc.free(abs);
    const root = try path_alloc.resolve(alloc, &.{base}, is_windows);
    defer alloc.free(root);
    const relative = relativeTo(root, abs);
    if (relative.ptr == root_marker.ptr or relative.ptr == abs.ptr) return .{ .abs = abs, .open = relative, .is_root = relative.ptr == root_marker.ptr };
    // Inside the working directory the policy and the path walk get the path with `/` separators, the way a
    // model writes it: the policy's patterns split on `/` only.
    const open_buf = try alloc.dupe(u8, relative);
    if (is_windows) std.mem.replaceScalar(u8, open_buf, '\\', '/');
    return .{ .abs = abs, .open = open_buf, .open_buf = open_buf };
}

/// What `relativeTo` returns for the root itself.
const root_marker = ".";

/// Zig writes a Windows drive in capitals and a UNC root without its last separator; Node's
/// `path.resolve` keeps the drive letter of the path that supplied it and ends `\\server\share\`.
fn nodeSpelling(alloc: Allocator, resolved: []const u8, input: []const u8, base: []const u8) Allocator.Error![]u8 {
    // UNC share roots need Node's final separator. Determine it before the
    // allocation instead of reallocating a path-length-dependent size class.
    const trailing = is_windows and std.mem.startsWith(u8, resolved, "\\\\") and blk: {
        const at = std.mem.indexOfScalar(u8, resolved[2..], '\\') orelse break :blk false;
        break :blk resolved.len > 3 + at and std.mem.indexOfScalar(u8, resolved[3 + at ..], '\\') == null;
    };
    const size = std.math.add(usize, resolved.len, @intFromBool(trailing)) catch return error.OutOfMemory;
    const out = try alloc.alloc(u8, size);
    @memcpy(out[0..resolved.len], resolved);
    if (trailing) out[resolved.len] = '\\';
    if (!is_windows) return out;
    if (out.len >= 2 and out[1] == ':') {
        // The device comes from the last path that has one: the input, else the base.
        const source = if (input.len >= 2 and input[1] == ':' and std.ascii.isAlphabetic(input[0])) input else base;
        if (source.len >= 2 and source[1] == ':' and std.ascii.eqlIgnoreCase(source[0..1], out[0..1])) out[0] = source[0];
    }
    return out;
}

/// `abs` below `root` as a relative path ("." for `root` itself); `abs` unchanged when it is outside.
pub fn relativeTo(root: []const u8, abs: []const u8) []const u8 {
    if (abs.len < root.len) return abs;
    const same = if (is_windows) std.ascii.eqlIgnoreCase(root, abs[0..root.len]) else std.mem.eql(u8, root, abs[0..root.len]);
    if (!same) return abs;
    if (abs.len == root.len) return root_marker;
    if (root.len > 0 and std.fs.path.isSep(root[root.len - 1])) return abs[root.len..];
    if (!std.fs.path.isSep(abs[root.len])) return abs;
    return abs[root.len + 1 ..];
}

/// The first ancestor of `abs` that exists and is not a directory: what Node's recursive `mkdir` trips
/// on when a file stands where a directory is needed (`EEXIST` on Windows).
pub fn fileAncestor(alloc: Allocator, abs: []const u8) Allocator.Error!?[]u8 {
    var it = std.fs.path.componentIterator(abs);
    while (it.next()) |comp| {
        if (comp.path.len == abs.len) break;
        const stat = iog.statFile(iog.cwd(), comp.path) catch continue;
        if (stat.kind != .directory) return try alloc.dupe(u8, comp.path);
    }
    return null;
}

/// A Node system error message: `CODE: description, syscall 'path'`.
pub fn nodeError(alloc: Allocator, code: []const u8, syscall: []const u8, path: ?[]const u8) Allocator.Error![]u8 {
    const desc: []const u8 = if (std.mem.eql(u8, code, "ENOENT")) "no such file or directory" else if (std.mem.eql(u8, code, "EISDIR")) "illegal operation on a directory" else if (std.mem.eql(u8, code, "EEXIST")) "file already exists" else if (std.mem.eql(u8, code, "ENOTDIR")) "not a directory" else if (std.mem.eql(u8, code, "EACCES")) "permission denied" else "operation not permitted";
    if (path) |p| return std.fmt.allocPrint(alloc, "{s}: {s}, {s} '{s}'", .{ code, desc, syscall, p });
    return std.fmt.allocPrint(alloc, "{s}: {s}, {s}", .{ code, desc, syscall });
}

// ---------------------------------------------------------------------------------------------
// Text (TextDecoder, dist/core/tools/truncate.js)
// ---------------------------------------------------------------------------------------------

/// WHATWG UTF-8 decoder with `stream: true` semantics: an incomplete sequence at the end of a chunk
/// waits for the next one; `finish` turns a trailing incomplete sequence into one U+FFFD.
pub const Utf8Decoder = struct {
    code_point: u32 = 0,
    seen: u8 = 0,
    needed: u8 = 0,
    lower: u8 = 0x80,
    upper: u8 = 0xBF,

    const replacement = "\xEF\xBF\xBD";

    fn reset(self: *Utf8Decoder) void {
        self.* = .{};
    }

    pub fn feed(self: *Utf8Decoder, alloc: Allocator, out: *std.ArrayList(u8), chunk: []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < chunk.len) {
            const b = chunk[i];
            if (self.needed == 0) {
                i += 1;
                switch (b) {
                    0x00...0x7F => try out.append(alloc, b),
                    0xC2...0xDF => {
                        self.needed = 1;
                        self.code_point = b & 0x1F;
                    },
                    0xE0...0xEF => {
                        if (b == 0xE0) self.lower = 0xA0;
                        if (b == 0xED) self.upper = 0x9F;
                        self.needed = 2;
                        self.code_point = b & 0xF;
                    },
                    0xF0...0xF4 => {
                        if (b == 0xF0) self.lower = 0x90;
                        if (b == 0xF4) self.upper = 0x8F;
                        self.needed = 3;
                        self.code_point = b & 0x7;
                    },
                    else => try out.appendSlice(alloc, replacement),
                }
                continue;
            }
            if (b < self.lower or b > self.upper) {
                // The byte is not part of the sequence: emit U+FFFD and read it again.
                self.reset();
                try out.appendSlice(alloc, replacement);
                continue;
            }
            self.lower = 0x80;
            self.upper = 0xBF;
            self.code_point = (self.code_point << 6) | (b & 0x3F);
            self.seen += 1;
            i += 1;
            if (self.seen == self.needed) {
                var buf: [4]u8 = undefined;
                // The byte ranges above admit only scalar values (no surrogates, nothing past U+10FFFF).
                const n = std.unicode.utf8Encode(@intCast(self.code_point), &buf) catch unreachable;
                try out.appendSlice(alloc, buf[0..n]);
                self.reset();
            }
        }
    }

    pub fn finish(self: *Utf8Decoder, alloc: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (self.needed != 0) {
            self.reset();
            try out.appendSlice(alloc, replacement);
        }
    }
};

/// `formatSize`: `${(bytes / 1024).toFixed(1)}KB`. JavaScript rounds a tie up; the quotient is exact
/// in binary, so integer arithmetic gives the same digits.
pub fn formatSize(buf: *[32]u8, bytes: usize) []const u8 {
    // At most 20 digits and a unit: the buffer cannot overflow.
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d}B", .{bytes}) catch unreachable;
    if (bytes < 1024 * 1024) {
        const tenths = (bytes * 10 + 512) / 1024;
        return std.fmt.bufPrint(buf, "{d}.{d}KB", .{ tenths / 10, tenths % 10 }) catch unreachable;
    }
    const tenths = (bytes * 10 + 524288) / 1048576;
    return std.fmt.bufPrint(buf, "{d}.{d}MB", .{ tenths / 10, tenths % 10 }) catch unreachable;
}

pub const default_max_lines: usize = 2000;
pub const default_max_bytes: usize = 50 * 1024;

pub const TruncatedBy = enum { lines, bytes };

pub const Truncation = struct {
    /// Borrowed from the text that was truncated.
    content: []const u8,
    truncated: bool,
    truncated_by: ?TruncatedBy,
    total_lines: usize,
    total_bytes: usize,
    output_lines: usize,
    output_bytes: usize,
    last_line_partial: bool,
    first_line_exceeds_limit: bool,
    max_lines: usize,
    max_bytes: usize,

    /// `JSON.stringify` of Pi's truncation result (`details.truncation`), keys in Pi's order.
    pub fn writeJson(self: Truncation, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{\"content\":");
        try pi_args.writeJsonString(w, self.content);
        try w.print(",\"truncated\":{},\"truncatedBy\":", .{self.truncated});
        if (self.truncated_by) |by| try w.print("\"{s}\"", .{@tagName(by)}) else try w.writeAll("null");
        try w.print(",\"totalLines\":{d},\"totalBytes\":{d},\"outputLines\":{d},\"outputBytes\":{d},\"lastLinePartial\":{},\"firstLineExceedsLimit\":{},\"maxLines\":{d},\"maxBytes\":{d}}}", .{
            self.total_lines,
            self.total_bytes,
            self.output_lines,
            self.output_bytes,
            self.last_line_partial,
            self.first_line_exceeds_limit,
            self.max_lines,
            self.max_bytes,
        });
    }
};

/// Number of lines `splitLinesForCounting` yields: the pieces between `\n`, without the empty piece a
/// trailing `\n` leaves; none for an empty text.
fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var n: usize = 1;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    if (text[text.len - 1] == '\n') n -= 1;
    return n;
}

/// `truncateTail`: the last lines that fit `max_lines` and `max_bytes`; a single last line that is too
/// long is cut to its tail at a character boundary.
pub fn truncateTail(text: []const u8, max_lines: usize, max_bytes: usize) Truncation {
    const total_bytes = text.len;
    const total_lines = countLines(text);
    if (total_lines <= max_lines and total_bytes <= max_bytes) return .{
        .content = text,
        .truncated = false,
        .truncated_by = null,
        .total_lines = total_lines,
        .total_bytes = total_bytes,
        .output_lines = total_lines,
        .output_bytes = total_bytes,
        .last_line_partial = false,
        .first_line_exceeds_limit = false,
        .max_lines = max_lines,
        .max_bytes = max_bytes,
    };
    // `body` has the trailing newline removed: its `\n`-separated pieces are the lines.
    const body = if (text.len > 0 and text[text.len - 1] == '\n') text[0 .. text.len - 1] else text;
    var out_lines: usize = 0;
    var out_bytes: usize = 0;
    var by: TruncatedBy = .lines;
    var partial = false;
    var content: []const u8 = body[body.len..];
    var end: usize = body.len;
    while (total_lines > 0 and out_lines < max_lines) {
        const start = if (std.mem.lastIndexOfScalar(u8, body[0..end], '\n')) |at| at + 1 else 0;
        const line = body[start..end];
        const line_bytes = line.len + (if (out_lines > 0) @as(usize, 1) else 0);
        if (out_bytes + line_bytes > max_bytes) {
            by = .bytes;
            if (out_lines == 0) {
                content = tailAtBoundary(line, max_bytes);
                out_lines = 1;
                out_bytes = content.len;
                partial = true;
            }
            break;
        }
        out_lines += 1;
        out_bytes += line_bytes;
        content = body[start..];
        if (start == 0) break;
        end = start - 1;
    }
    if (out_lines >= max_lines and out_bytes <= max_bytes) by = .lines;
    return .{
        .content = content,
        .truncated = true,
        .truncated_by = by,
        .total_lines = total_lines,
        .total_bytes = total_bytes,
        .output_lines = out_lines,
        .output_bytes = content.len,
        .last_line_partial = partial,
        .first_line_exceeds_limit = false,
        .max_lines = max_lines,
        .max_bytes = max_bytes,
    };
}

/// `truncateStringToBytesFromEnd`: the last `max_bytes` of `line`, advanced to a character boundary.
fn tailAtBoundary(line: []const u8, max_bytes: usize) []const u8 {
    if (line.len <= max_bytes) return line;
    var start = line.len - max_bytes;
    while (start < line.len and (line[start] & 0xC0) == 0x80) start += 1;
    return line[start..];
}

// ---------------------------------------------------------------------------------------------
// Output accumulator (dist/core/tools/output-accumulator.js)
// ---------------------------------------------------------------------------------------------

/// Tracks a command's output with bounded memory: a decoded tail for the model and a temp file with
/// the whole output once it no longer fits.
pub const Accumulator = struct {
    alloc: Allocator,
    max_lines: usize = default_max_lines,
    max_bytes: usize = default_max_bytes,
    /// Directory of the spill file (`os.tmpdir()`).
    temp_dir: []const u8,
    /// Spill file name prefix: `pi-bash` or `pi-powershell`.
    prefix: []const u8 = "pi-bash",
    decoder: Utf8Decoder = .{},
    raw_chunks: std.ArrayList([]u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    tail_starts_at_line_boundary: bool = true,
    total_raw_bytes: usize = 0,
    total_decoded_bytes: usize = 0,
    completed_lines: usize = 0,
    total_lines: usize = 0,
    current_line_bytes: usize = 0,
    has_open_line: bool = false,
    finished: bool = false,
    temp_path: ?[]u8 = null,
    temp_file: ?std.Io.File = null,
    /// A failed write to the spill file; reported when the command ends.
    temp_error: ?anyerror = null,
    scratch: std.ArrayList(u8) = .empty,

    pub const Snapshot = struct {
        content: []const u8,
        truncation: Truncation,
        full_output_path: ?[]const u8,
    };

    pub fn deinit(self: *Accumulator) void {
        for (self.raw_chunks.items) |chunk| self.alloc.free(chunk);
        self.raw_chunks.deinit(self.alloc);
        self.tail.deinit(self.alloc);
        self.scratch.deinit(self.alloc);
        if (self.temp_file) |file| file.close(iog.get());
        if (self.temp_path) |path| self.alloc.free(path);
    }

    pub fn append(self: *Accumulator, data: []const u8) !void {
        std.debug.assert(!self.finished);
        self.total_raw_bytes += data.len;
        self.scratch.clearRetainingCapacity();
        try self.decoder.feed(self.alloc, &self.scratch, data);
        try self.appendDecoded(self.scratch.items);
        if (self.temp_file != null or self.shouldUseTempFile()) {
            try self.ensureTempFile();
            self.writeTemp(data);
        } else if (data.len > 0) {
            const copy = try self.alloc.dupe(u8, data);
            errdefer self.alloc.free(copy);
            try self.raw_chunks.append(self.alloc, copy);
        }
    }

    pub fn finish(self: *Accumulator) !void {
        if (self.finished) return;
        self.finished = true;
        self.scratch.clearRetainingCapacity();
        try self.decoder.finish(self.alloc, &self.scratch);
        try self.appendDecoded(self.scratch.items);
        if (self.shouldUseTempFile()) try self.ensureTempFile();
    }

    /// The text Pi shows and its truncation. `persist_if_truncated` creates the spill file.
    pub fn snapshot(self: *Accumulator, persist_if_truncated: bool) !Snapshot {
        return self.snapshotOf(self.snapshotText(), persist_if_truncated);
    }

    /// Pi's user shell applies truncateTail directly to the rolling text.
    /// Keep a partial leading line here: it can be the only line, followed
    /// by a final LF. The tool accumulator uses its own line-boundary rules.
    pub fn shellSnapshot(self: *Accumulator) !Snapshot {
        return self.snapshotOf(self.tail.items, true);
    }

    fn snapshotOf(self: *Accumulator, text: []const u8, persist_if_truncated: bool) !Snapshot {
        const tail_truncation = truncateTail(text, self.max_lines, self.max_bytes);
        const truncated = self.total_lines > self.max_lines or self.total_decoded_bytes > self.max_bytes;
        var truncation = tail_truncation;
        truncation.truncated = truncated;
        truncation.truncated_by = if (truncated)
            (tail_truncation.truncated_by orelse if (self.total_decoded_bytes > self.max_bytes) .bytes else .lines)
        else
            null;
        truncation.total_lines = self.total_lines;
        truncation.total_bytes = self.total_decoded_bytes;
        if (persist_if_truncated and truncated) try self.ensureTempFile();
        return .{ .content = tail_truncation.content, .truncation = truncation, .full_output_path = self.temp_path };
    }

    /// Closes the spill file; the output is complete.
    pub fn closeTemp(self: *Accumulator) !void {
        if (self.temp_file) |file| {
            file.close(iog.get());
            self.temp_file = null;
        }
        if (self.temp_error) |err| return err;
    }

    pub const FullOutput = struct { content: []u8, truncated: bool };

    /// `OutputAccumulator.readFullOutput(maxBytes)` (Pi 1.4.0 `output-accumulator.js:115-147`): the
    /// complete output for callers that can take more than the display snapshot — the decode of the raw
    /// chunks when nothing spilled, else the spill file whole while it fits, else its first
    /// `max_bytes / 2` and last `max_bytes - max_bytes / 2` bytes around `[... N bytes omitted ...]`.
    /// The head keeps no partial trailing sequence (`decode(head, {stream: true})`); the tail starts on a
    /// character boundary and decodes a partial trailing sequence to U+FFFD. Call after `snapshot` and
    /// `closeTemp`. The content belongs to `self.alloc`.
    pub fn readFullOutput(self: *Accumulator, max_bytes: usize) !FullOutput {
        const path = self.temp_path orelse {
            var raw: std.ArrayList(u8) = .empty;
            defer raw.deinit(self.alloc);
            for (self.raw_chunks.items) |chunk| try raw.appendSlice(self.alloc, chunk);
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(self.alloc);
            var decoder: Utf8Decoder = .{};
            try decoder.feed(self.alloc, &text, raw.items);
            try decoder.finish(self.alloc, &text);
            return .{ .content = try text.toOwnedSlice(self.alloc), .truncated = false };
        };
        const file = try iog.openFileAbsolute(path, .{});
        defer file.close(iog.get());
        const size = (try file.stat(iog.get())).size;
        if (size <= max_bytes) {
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(self.alloc);
            var decoder: Utf8Decoder = .{};
            var offset: u64 = 0;
            var buf: [64 * 1024]u8 = undefined;
            while (true) {
                const n = try file.readPositionalAll(iog.get(), &buf, offset);
                if (n == 0) break;
                try decoder.feed(self.alloc, &text, buf[0..n]);
                offset += n;
            }
            try decoder.finish(self.alloc, &text);
            return .{ .content = try text.toOwnedSlice(self.alloc), .truncated = false };
        }
        const head_bytes = max_bytes / 2;
        const tail_bytes = max_bytes - head_bytes;
        const head = try self.alloc.alloc(u8, head_bytes);
        defer self.alloc.free(head);
        _ = try file.readPositionalAll(iog.get(), head, 0);
        const tail = try self.alloc.alloc(u8, tail_bytes);
        defer self.alloc.free(tail);
        _ = try file.readPositionalAll(iog.get(), tail, size - tail_bytes);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer out.deinit();
        // The head is a streaming decode: an incomplete trailing sequence is held back, not replaced.
        var head_decoder: Utf8Decoder = .{};
        var head_text: std.ArrayList(u8) = .empty;
        defer head_text.deinit(self.alloc);
        try head_decoder.feed(self.alloc, &head_text, head);
        var tail_start: usize = 0;
        while (tail_start < tail.len and tail[tail_start] & 0xc0 == 0x80) tail_start += 1;
        var tail_decoder: Utf8Decoder = .{};
        var tail_text: std.ArrayList(u8) = .empty;
        defer tail_text.deinit(self.alloc);
        try tail_decoder.feed(self.alloc, &tail_text, tail[tail_start..]);
        try tail_decoder.finish(self.alloc, &tail_text);
        const omitted = size - head_bytes - tail_bytes;
        try out.writer.print("{s}\n\n[... {d} bytes omitted ...]\n\n{s}", .{ head_text.items, omitted, tail_text.items });
        return .{ .content = try out.toOwnedSlice(), .truncated = true };
    }

    /// Bytes of the line the output ended in (`getLastLineBytes`).
    pub fn lastLineBytes(self: *const Accumulator) usize {
        return self.current_line_bytes;
    }

    fn maxRolling(self: *const Accumulator) usize {
        return @max(self.max_bytes * 2, 1);
    }

    fn shouldUseTempFile(self: *const Accumulator) bool {
        return self.total_raw_bytes > self.max_bytes or self.total_decoded_bytes > self.max_bytes or self.total_lines > self.max_lines;
    }

    fn appendDecoded(self: *Accumulator, text: []const u8) !void {
        if (text.len == 0) return;
        self.total_decoded_bytes += text.len;
        try self.tail.appendSlice(self.alloc, text);
        if (self.tail.items.len > self.maxRolling() * 2) self.trimTail();
        var newlines: usize = 0;
        var last_newline: usize = 0;
        for (text, 0..) |c, i| {
            if (c == '\n') {
                newlines += 1;
                last_newline = i;
            }
        }
        if (newlines == 0) {
            self.current_line_bytes += text.len;
            self.has_open_line = true;
        } else {
            self.completed_lines += newlines;
            const after = text[last_newline + 1 ..];
            self.current_line_bytes = after.len;
            self.has_open_line = after.len > 0;
        }
        self.total_lines = self.completed_lines + @intFromBool(self.has_open_line);
    }

    fn trimTail(self: *Accumulator) void {
        const len = self.tail.items.len;
        if (len <= self.maxRolling()) return;
        var start = len - self.maxRolling();
        while (start < len and (self.tail.items[start] & 0xC0) == 0x80) start += 1;
        if (start != 0) self.tail_starts_at_line_boundary = self.tail.items[start - 1] == '\n';
        std.mem.copyForwards(u8, self.tail.items[0 .. len - start], self.tail.items[start..]);
        self.tail.shrinkRetainingCapacity(len - start);
    }

    fn snapshotText(self: *const Accumulator) []const u8 {
        if (self.tail_starts_at_line_boundary) return self.tail.items;
        const first_newline = std.mem.indexOfScalar(u8, self.tail.items, '\n') orelse return self.tail.items;
        return self.tail.items[first_newline + 1 ..];
    }

    fn ensureTempFile(self: *Accumulator) !void {
        if (self.temp_path != null) return;
        var id: [8]u8 = undefined;
        iog.randomBytes(&id);
        const hex = std.fmt.bytesToHex(id, .lower);
        const sep: []const u8 = if (is_windows) "\\" else "/";
        const path = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}-{s}.log", .{ self.temp_dir, sep, self.prefix, hex });
        errdefer self.alloc.free(path);
        const file = try iog.createFileAbsolute(path, .{
            .exclusive = true,
            .permissions = if (is_windows) .default_file else .fromMode(0o600),
        });
        self.temp_path = path;
        self.temp_file = file;
        for (self.raw_chunks.items) |chunk| {
            self.writeTemp(chunk);
            self.alloc.free(chunk);
        }
        self.raw_chunks.clearRetainingCapacity();
    }

    fn writeTemp(self: *Accumulator, data: []const u8) void {
        const file = self.temp_file orelse return;
        iog.fileWriteAll(file, data) catch |err| {
            if (self.temp_error == null) self.temp_error = err;
        };
    }
};

// ---------------------------------------------------------------------------------------------
// Node's temporary directory
// ---------------------------------------------------------------------------------------------

/// Node `os.tmpdir()`: the directory Pi puts `pi-bash-<id>.log` spill files in.
pub fn tempDir(alloc: Allocator) Allocator.Error![]u8 {
    var env = iog.environMap(alloc) catch return error.OutOfMemory;
    defer env.deinit();
    var chosen: []const u8 = "";
    var fallback: ?[]u8 = null;
    defer if (fallback) |text| alloc.free(text);
    if (is_windows) {
        for ([_][]const u8{ "TEMP", "TMP" }) |key| {
            if (envGet(&env, key)) |value| {
                if (value.len != 0) {
                    chosen = value;
                    break;
                }
            }
        }
        if (chosen.len == 0) {
            const root = envGet(&env, "SystemRoot") orelse envGet(&env, "windir") orelse "C:\\Windows";
            fallback = try std.fmt.allocPrint(alloc, "{s}\\temp", .{root});
            chosen = fallback.?;
        }
    } else {
        for ([_][]const u8{ "TMPDIR", "TMP", "TEMP", "TEMPDIR" }) |key| {
            if (envGet(&env, key)) |value| {
                if (value.len != 0) {
                    chosen = value;
                    break;
                }
            }
        }
        if (chosen.len == 0) chosen = "/tmp";
    }
    return alloc.dupe(u8, stripTrailing(chosen));
}

/// Windows environment names are case-insensitive.
fn envGet(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    if (env.get(key)) |value| return value;
    var it = env.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) return entry.value_ptr.*;
    }
    return null;
}

/// Node drops one trailing separator unless the path is a root (`C:\` or `/`).
fn stripTrailing(path: []const u8) []const u8 {
    if (path.len > 1 and (path[path.len - 1] == '/' or path[path.len - 1] == '\\')) {
        if (is_windows and path.len == 3 and path[1] == ':') return path;
        return path[0 .. path.len - 1];
    }
    return path;
}

// ---------------------------------------------------------------------------------------------
// Arguments (dist/core/tools/edit.js prepareEditArguments)
// ---------------------------------------------------------------------------------------------

fn isSingleEdit(v: Value) bool {
    if (v != .object) return false;
    const old = v.object.get("oldText") orelse return false;
    const new = v.object.get("newText") orelse return false;
    return old == .string and new == .string;
}

/// Pi's `prepareArguments` for `edit`, over the raw argument JSON: `edits` sent as a JSON string or as
/// one edit object become an array, and a legacy `oldText`/`newText` pair is appended to `edits`.
/// Anything that is not a JSON object is returned as it is (validation then refuses it).
pub fn prepareEditArguments(alloc: Allocator, raw: []const u8) ![]u8 {
    // Arguments beyond the validator's size or nesting bounds are passed on unchanged:
    // validation rejects them, and the JSON writer below recurses once per level.
    todo_input.preflight(raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return alloc.dupe(u8, raw),
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(Value, a, raw, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return alloc.dupe(u8, raw),
    };
    const prepared = try prepareEdit(a, parsed, false);
    if (!prepared.changed) return alloc.dupe(u8, raw);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    pi_args.writeJson(&out.writer, prepared.value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return out.toOwnedSlice();
}

/// Pi prepareArguments over owned live values. The input and result belong to
/// the caller's arena; the map may be mutated. No serialization is performed.
pub fn prepareEditValue(alloc: Allocator, value: Value) !Value {
    return (try prepareEdit(alloc, value, true)).value;
}

const EditPrepared = struct { value: Value, changed: bool };

fn prepareEdit(alloc: Allocator, original: Value, live: bool) !EditPrepared {
    const unchanged: EditPrepared = .{ .value = original, .changed = false };
    if (original != .object) return unchanged;
    var args = original.object;
    var changed = false;
    if (args.get("edits")) |edits| {
        if (edits == .string) {
            const parsed = parseEditInner(alloc, edits.string, live) catch |err| switch (err) {
                error.EditPreparationLimit => return unchanged,
                else => return err,
            };
            if (parsed) |inner| {
                if (inner == .array) {
                    try args.put(alloc, "edits", inner);
                    changed = true;
                } else if (isSingleEdit(inner)) {
                    var list = std.json.Array.init(alloc);
                    try list.append(inner);
                    try args.put(alloc, "edits", .{ .array = list });
                    changed = true;
                }
            }
        } else if (isSingleEdit(edits)) {
            var list = std.json.Array.init(alloc);
            try list.append(edits);
            try args.put(alloc, "edits", .{ .array = list });
            changed = true;
        }
    }
    legacy: {
        const old = args.get("oldText") orelse break :legacy;
        const new = args.get("newText") orelse break :legacy;
        if (old != .string or new != .string) break :legacy;
        var list = std.json.Array.init(alloc);
        if (args.get("edits")) |edits| if (edits == .array) try list.appendSlice(edits.array.items);
        var pair: std.json.ObjectMap = .empty;
        try pair.put(alloc, "oldText", old);
        try pair.put(alloc, "newText", new);
        try list.append(.{ .object = pair });
        _ = args.orderedRemove("oldText");
        _ = args.orderedRemove("newText");
        try args.put(alloc, "edits", .{ .array = list });
        changed = true;
    }
    return .{ .value = .{ .object = args }, .changed = changed };
}

fn parseEditInner(alloc: Allocator, text: []const u8, live: bool) !?Value {
    if (live) {
        const pj = @import("../pi_stream_json.zig");
        var inner = pj.parseStrict(alloc, text, .{ .input_encoding = .wtf8, .max_depth = 32 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LimitExceeded => return error.InputLimit,
            // JSON.parse syntax failures leave edits as its original string.
            else => return null,
        };
        defer inner.deinit();
        return try pi_args.fromPi(alloc, inner.value);
    }
    todo_input.preflight(text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidRawJson => return null,
        else => return error.EditPreparationLimit,
    };
    return std.json.parseFromSliceLeaky(Value, alloc, text, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.EditPreparationLimit,
    };
}

// ---------------------------------------------------------------------------------------------
// Images (dist/utils/mime.js, dist/utils/image-resize-core.js)
// ---------------------------------------------------------------------------------------------

const png_signature = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a };

fn be32(b: []const u8, at: usize) u32 {
    if (at + 4 > b.len) return 0;
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

fn le32(b: []const u8, at: usize) u32 {
    if (at + 4 > b.len) return 0;
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn le16(b: []const u8, at: usize) u16 {
    if (at + 2 > b.len) return 0;
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

fn isAnimatedPng(b: []const u8) bool {
    var offset: usize = png_signature.len;
    while (offset + 8 <= b.len) {
        const chunk_len = be32(b, offset);
        const kind = b[offset + 4 ..][0..4];
        if (std.mem.eql(u8, kind, "acTL")) return true;
        if (std.mem.eql(u8, kind, "IDAT")) return false;
        const next = offset + 8 + @as(usize, chunk_len) + 4;
        if (next <= offset or next > b.len) return false;
        offset = next;
    }
    return false;
}

fn isBmp(b: []const u8) bool {
    if (b.len < 26) return false;
    const declared = le32(b, 2);
    const pixel_offset = le32(b, 10);
    const dib = le32(b, 14);
    if (declared != 0 and declared < 26) return false;
    // JavaScript adds these as numbers; in 32 bits a crafted header would overflow.
    if (@as(u64, pixel_offset) < 14 + @as(u64, dib)) return false;
    if (declared != 0 and pixel_offset >= declared) return false;
    var planes: u16 = undefined;
    var bits: u16 = undefined;
    if (dib == 12) {
        planes = le16(b, 22);
        bits = le16(b, 24);
    } else if (dib >= 40 and dib <= 124) {
        if (b.len < 30) return false;
        planes = le16(b, 26);
        bits = le16(b, 28);
    } else return false;
    if (planes != 1) return false;
    return switch (bits) {
        1, 4, 8, 16, 24, 32 => true,
        else => false,
    };
}

/// `detectSupportedImageMimeType` over the first 4100 bytes of a file.
pub fn detectImageMime(head: []const u8) ?[]const u8 {
    if (head.len >= 3 and head[0] == 0xff and head[1] == 0xd8 and head[2] == 0xff) {
        return if (head.len > 3 and head[3] == 0xf7) null else "image/jpeg";
    }
    if (head.len >= png_signature.len and std.mem.eql(u8, head[0..png_signature.len], &png_signature)) {
        const is_png = head.len >= 16 and be32(head, 8) == 13 and std.mem.eql(u8, head[12..16], "IHDR");
        return if (is_png and !isAnimatedPng(head)) "image/png" else null;
    }
    if (std.mem.startsWith(u8, head, "GIF")) return "image/gif";
    if (head.len >= 12 and std.mem.eql(u8, head[0..4], "RIFF") and std.mem.eql(u8, head[8..12], "WEBP")) return "image/webp";
    if (std.mem.startsWith(u8, head, "BM") and isBmp(head)) return "image/bmp";
    return null;
}

pub const Dimensions = struct { width: u32, height: u32 };

/// Width and height of a PNG, JPEG, GIF or WebP image; null when the header does not give them.
pub fn imageDimensions(mime: []const u8, b: []const u8) ?Dimensions {
    if (std.mem.eql(u8, mime, "image/png")) {
        if (b.len < 24) return null;
        return .{ .width = be32(b, 16), .height = be32(b, 20) };
    }
    if (std.mem.eql(u8, mime, "image/gif")) {
        if (b.len < 10) return null;
        return .{ .width = le16(b, 6), .height = le16(b, 8) };
    }
    if (std.mem.eql(u8, mime, "image/jpeg")) return jpegDimensions(b);
    if (std.mem.eql(u8, mime, "image/webp")) return webpDimensions(b);
    return null;
}

fn jpegDimensions(b: []const u8) ?Dimensions {
    var i: usize = 2;
    while (i + 4 <= b.len) {
        if (b[i] != 0xff) {
            i += 1;
            continue;
        }
        const marker = b[i + 1];
        if (marker == 0xff) {
            i += 1;
            continue;
        }
        if (marker == 0xd8 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
            i += 2;
            continue;
        }
        if (i + 4 > b.len) return null;
        const seg_len = std.mem.readInt(u16, b[i + 2 ..][0..2], .big);
        const is_sof = marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc;
        if (is_sof) {
            if (i + 9 > b.len) return null;
            return .{
                .height = std.mem.readInt(u16, b[i + 5 ..][0..2], .big),
                .width = std.mem.readInt(u16, b[i + 7 ..][0..2], .big),
            };
        }
        if (seg_len < 2) return null;
        // A segment may be 0xFFFF bytes long: add in usize, not in the u16 of its length.
        i += 2 + @as(usize, seg_len);
    }
    return null;
}

fn webpDimensions(b: []const u8) ?Dimensions {
    if (b.len < 30) return null;
    const kind = b[12..16];
    if (std.mem.eql(u8, kind, "VP8 ")) {
        return .{ .width = le16(b, 26) & 0x3fff, .height = le16(b, 28) & 0x3fff };
    }
    if (std.mem.eql(u8, kind, "VP8L")) {
        const bits = le32(b, 21);
        return .{ .width = (bits & 0x3fff) + 1, .height = ((bits >> 14) & 0x3fff) + 1 };
    }
    if (std.mem.eql(u8, kind, "VP8X")) {
        const w = @as(u32, b[24]) | (@as(u32, b[25]) << 8) | (@as(u32, b[26]) << 16);
        const h = @as(u32, b[27]) | (@as(u32, b[28]) << 8) | (@as(u32, b[29]) << 16);
        return .{ .width = w + 1, .height = h + 1 };
    }
    return null;
}

/// Pi's inline image limits (`image-resize-core.js`): an image inside all of them is sent as it is.
pub const image_max_edge: u32 = 2000;
pub const image_max_base64: usize = 4718592; // 4.5 * 1024 * 1024
