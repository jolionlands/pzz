//! Terminal color depth detection from environment variables.
//!
//! Pi 1.4.0 draws through chalk, whose `supports-color` decides how many
//! colours the terminal has (`.pi-ref/1.4.0/pi-tui/dist/colors.js` picks its
//! mode from that level, and the bundled `node_modules/supports-color/index.js`
//! is the module below). `detect` answers the same questions in the same order:
//!
//! 1. `FORCE_COLOR` (and pz's own `NO_COLOR`) answer first; `FORCE_COLOR` is
//!    also the floor every later answer relaxes to.
//! 2. `TERM=dumb` has no colours but the floor.
//! 3. **The host.** On Windows it is the console's build number, not the
//!    environment: `supports-color` asks `os.release()` and answers truecolor
//!    for build 14931 and up (the first release with 16m colours) and 256
//!    colours for 10586 and up. A Windows Terminal or a ConPTY therefore has
//!    truecolor with no `COLORTERM` set, and a `TERM` that a shell exported on
//!    the way in (`xterm-256color` under Git Bash, say) does not downgrade it.
//! 4. CI hosts, TeamCity, `COLORTERM`, `TERM_PROGRAM` and finally the `TERM`
//!    spelling.
//!
//! pz's own answer for a terminal that says nothing at all is still truecolor
//! (`docs/terminal-setup.md`): `detect` has no stream to ask, and a run whose
//! terminal never advertises 24-bit colour is the normal case on Windows.

const std = @import("std");
const builtin = @import("builtin");
const frame = @import("frame.zig");
const envz = @import("../../env.zig");

pub const ColorDepth = enum {
    none,
    basic,
    c256,
    truecolor,
};

/// What the terminal reported, as supports-color's level: 0 no colour, 1 the
/// basic 16, 2 the 256-colour cube, 3 24-bit.
pub const level_max: u2 = 3;

pub fn detect() ColorDepth {
    return depthOf(.{ .windows_build = hostBuildNumber() });
}

/// The answers `detect` reads, so every rule below can be pinned on any host
/// without touching the process environment.
pub const Probe = struct {
    /// The environment, by name. `envz.lookup` is pz's own read: it takes a
    /// name known only at run time and its value is valid until the next call,
    /// which is why the rules below compare a value before reading the next.
    get: *const fn (key: []const u8) ?[]const u8 = envz.lookup,
    /// The console's build number when the host is Windows, else null. `detect`
    /// fills it in; a test passes the host it wants (`null` is not Windows).
    windows_build: ?u32 = null,
};

pub fn depthOf(probe: Probe) ColorDepth {
    return switch (levelOf(probe)) {
        0 => .none,
        1 => .basic,
        2 => .c256,
        3 => .truecolor,
    };
}

/// supports-color's `_supportsColor`, minus the `stream.isTTY` question: a TUI
/// run is on a terminal by the time it asks.
fn levelOf(probe: Probe) u2 {
    // `envForceColor`: "0"/"false" is off, "1"/"true"/"" is the basic 16, and a
    // number up to 3 is that level.
    const forced = forcedLevel(probe);
    if (forced) |level| {
        if (level == 0) return 0;
    }
    // supports-color's `min`: the level the answers relax to when they say
    // nothing, `FORCE_COLOR` or nothing at all.
    const min: u2 = forced orelse 0;
    // pz's own answer for a terminal that says nothing at all: truecolor
    // (`docs/terminal-setup.md`), or `FORCE_COLOR` when it set the floor.
    const assumed: u2 = forced orelse 3;

    // pz's own switch, documented in `docs/environment-variables.md`: a run
    // that asks for no colour gets none.
    if (probe.get("NO_COLOR") != null) return 0;

    if (is(probe.get("TERM"), "dumb")) return min;

    // The host answers before the environment does.
    if (probe.windows_build) |build| {
        if (build >= 14931) return 3;
        if (build >= 10586) return 2;
        return 1;
    }

    if (probe.get("CI") != null) {
        if (anySet(probe, &.{ "GITHUB_ACTIONS", "GITEA_ACTIONS", "CIRCLECI" })) return 3;
        if (anySet(probe, &.{ "TRAVIS", "APPVEYOR", "GITLAB_CI", "BUILDKITE", "DRONE" })) return 1;
        if (is(probe.get("CI_NAME"), "codeship")) return 1;
        return min;
    }

    if (probe.get("TEAMCITY_VERSION")) |version| return if (teamcityBrave(version)) 1 else 0;

    if (is(probe.get("COLORTERM"), "truecolor")) return 3;
    if (probe.get("TERM")) |term| {
        if (isTruecolorTerm(term)) return 3;
    }
    if (probe.get("TERM_PROGRAM")) |program| {
        // iTerm 3 speaks 24-bit colour, iTerm 2 the 256-colour cube.
        if (is(program, "iTerm.app")) {
            const major = majorVersion(probe.get("TERM_PROGRAM_VERSION"));
            return if (major >= 3) 3 else 2;
        }
        if (is(program, "Apple_Terminal")) return 2;
    }
    if (probe.get("TERM")) |term| {
        if (endsWithCube(term)) return 2;
        if (speaksAnsi(term)) return 1;
        return assumed;
    }
    if (probe.get("COLORTERM") != null) return 1;
    return assumed;
}

fn forcedLevel(probe: Probe) ?u2 {
    const value = probe.get("FORCE_COLOR") orelse return null;
    if (is(value, "true")) return 1;
    if (is(value, "false")) return 0;
    if (value.len == 0) return 1;
    const level = std.fmt.parseInt(u2, value, 10) catch return null;
    return if (level <= level_max) level else null;
}

fn anySet(probe: Probe, names: []const []const u8) bool {
    for (names) |name| if (probe.get(name) != null) return true;
    return false;
}

fn is(value: ?[]const u8, want: []const u8) bool {
    const got = value orelse return false;
    return std.mem.eql(u8, got, want);
}

/// `xterm-kitty`, `xterm-ghostty` and `wezterm` are truecolor by name.
fn isTruecolorTerm(term: []const u8) bool {
    return is(term, "xterm-kitty") or is(term, "xterm-ghostty") or is(term, "wezterm");
}

/// supports-color's `/-256(color)?$/i`.
fn endsWithCube(term: []const u8) bool {
    return endsWithIgnoreCase(term, "-256color") or endsWithIgnoreCase(term, "-256");
}

/// Whether `haystack` ends with `needle`, ignoring ASCII case.
fn endsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - needle.len ..], needle);
}

/// supports-color's `/^screen|^xterm|^vt100|^vt220|^rxvt|color|ansi|cygwin|linux/i`.
fn speaksAnsi(term: []const u8) bool {
    for ([_][]const u8{ "screen", "xterm", "vt100", "vt220", "rxvt" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(term, prefix)) return true;
    }
    for ([_][]const u8{ "color", "ansi", "cygwin", "linux" }) |needle| {
        if (containsIgnoreCase(term, needle)) return true;
    }
    return false;
}

/// Whether `haystack` holds `needle`, ignoring ASCII case.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var at: usize = 0;
    while (at + needle.len <= haystack.len) : (at += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[at..][0..needle.len], needle)) return true;
    }
    return false;
}

/// supports-color's `/^(9\.(0*[1-9]\d*\.)|\d{2,}\.)/`: TeamCity 9.1 and up
/// speaks basic colour, an older one does not.
fn teamcityBrave(version: []const u8) bool {
    if (std.mem.startsWith(u8, version, "9.")) {
        const rest = version[2..];
        var digits: usize = 0;
        while (digits < rest.len and rest[digits] == '0') : (digits += 1) {}
        if (digits < rest.len and std.ascii.isDigit(rest[digits]) and rest[digits] != '0') {
            var at = digits;
            while (at < rest.len and std.ascii.isDigit(rest[at])) : (at += 1) {}
            return at < rest.len and rest[at] == '.';
        }
        return false;
    }
    var at: usize = 0;
    while (at < version.len and std.ascii.isDigit(version[at])) : (at += 1) {}
    return at >= 2 and at < version.len and version[at] == '.';
}

/// The major number of a `TERM_PROGRAM_VERSION` (`"3.4.19"` → 3), 0 when it
/// does not start with one.
fn majorVersion(value: ?[]const u8) u32 {
    const text = value orelse return 0;
    const end = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
    return std.fmt.parseInt(u32, text[0..end], 10) catch 0;
}

/// The console's build number, the number Node's `os.release()` reports, or null
/// off Windows. This is the question supports-color answers instead of reading
/// `TERM`, and it is why a Windows Terminal is truecolor without `COLORTERM`.
/// The count comes from the process environment block: no syscall, no extra
/// library, and the same number `os.release()` splits into `10.0.<build>`.
fn hostBuildNumber() ?u32 {
    if (builtin.os.tag != .windows) return null;
    return @as(u32, std.os.windows.peb().OSBuildNumber);
}


/// Convert 0-255 channel to 6-level cube index.
fn chanTo6(v: u8) u8 {
    if (v < 48) return 0;
    return @intCast((@as(u16, v) - 35) / 40);
}

/// Reverse: cube index → representative 0-255 value.
fn cubeVal(i: u8) u8 {
    if (i == 0) return 0;
    return @as(u8, i) * 40 + 55;
}

/// Squared distance between two u8 values.
fn sq(a: u8, b: u8) u32 {
    const d: i32 = @as(i32, a) - @as(i32, b);
    return @intCast(d * d);
}

pub fn rgbTo256(r: u8, g: u8, b: u8) u8 {
    // Cube approximation
    const cr = chanTo6(r);
    const cg = chanTo6(g);
    const cb = chanTo6(b);
    const cube_idx: u8 = 16 + 36 * cr + 6 * cg + cb;
    const cube_dist = sq(r, cubeVal(cr)) + sq(g, cubeVal(cg)) + sq(b, cubeVal(cb));

    // Grayscale approximation (values 8, 18, 28, ..., 238)
    const avg: u8 = @intCast((@as(u16, r) + @as(u16, g) + @as(u16, b)) / 3);
    const gi: u8 = if (avg < 4) 0 else if (avg > 243) 23 else @intCast((@as(u16, avg) - 3) / 10);
    const gv: u8 = gi * 10 + 8;
    const gray_dist = sq(r, gv) + sq(g, gv) + sq(b, gv);

    if (gray_dist < cube_dist) {
        return 232 + gi;
    }
    return cube_idx;
}

/// Map RGB to nearest basic color (0-7).
pub fn rgbToBasic(r: u8, g: u8, b: u8) u3 {
    // Basic ANSI: 0=black 1=red 2=green 3=yellow 4=blue 5=magenta 6=cyan 7=white
    // Use simple threshold decomposition.
    const rb: u1 = if (r >= 128) 1 else 0;
    const gb: u1 = if (g >= 128) 1 else 0;
    const bb: u1 = if (b >= 128) 1 else 0;
    // ANSI order: bit0=red, bit1=green, bit2=blue
    return @as(u3, bb) << 2 | @as(u3, gb) << 1 | rb;
}

pub fn writeColor(out: anytype, layer: Layer, c: frame.Color, cap: ColorDepth) !void {
    const base = @intFromEnum(layer);
    switch (cap) {
        .none => {},
        .truecolor => switch (c) {
            .default => {},
            .idx => |n| try writeFmt(out, ";{};5;{}", .{ base, n }),
            .rgb => |v| try writeFmt(out, ";{};2;{};{};{}", .{
                base, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff,
            }),
        },
        .c256 => switch (c) {
            .default => {},
            .idx => |n| try writeFmt(out, ";{};5;{}", .{ base, n }),
            .rgb => |v| {
                const r: u8 = @intCast((v >> 16) & 0xff);
                const g: u8 = @intCast((v >> 8) & 0xff);
                const b: u8 = @intCast(v & 0xff);
                try writeFmt(out, ";{};5;{}", .{ base, rgbTo256(r, g, b) });
            },
        },
        .basic => switch (c) {
            .default => {},
            .idx => |n| {
                // idx 0-7 → basic, 8-15 → bright basic, else → convert
                if (n < 8) {
                    const off: u8 = if (base == 38) 30 else 40;
                    try writeFmt(out, ";{}", .{off + n});
                } else if (n < 16) {
                    const off: u8 = if (base == 38) 90 else 100;
                    try writeFmt(out, ";{}", .{off + n - 8});
                } else {
                    // Convert 256-color idx to rgb, then to basic
                    const rgb = idx256ToRgb(n);
                    const bi = rgbToBasic(rgb[0], rgb[1], rgb[2]);
                    const off: u8 = if (base == 38) 30 else 40;
                    try writeFmt(out, ";{}", .{off + @as(u8, bi)});
                }
            },
            .rgb => |v| {
                const r: u8 = @intCast((v >> 16) & 0xff);
                const g: u8 = @intCast((v >> 8) & 0xff);
                const b: u8 = @intCast(v & 0xff);
                const bi = rgbToBasic(r, g, b);
                const off: u8 = if (base == 38) 30 else 40;
                try writeFmt(out, ";{}", .{off + @as(u8, bi)});
            },
        },
    }
}

fn idx256ToRgb(n: u8) [3]u8 {
    if (n < 16) {
        // Standard colors - approximate
        const table = [16][3]u8{
            .{ 0, 0, 0 },       .{ 128, 0, 0 },   .{ 0, 128, 0 },   .{ 128, 128, 0 },
            .{ 0, 0, 128 },     .{ 128, 0, 128 }, .{ 0, 128, 128 }, .{ 192, 192, 192 },
            .{ 128, 128, 128 }, .{ 255, 0, 0 },   .{ 0, 255, 0 },   .{ 255, 255, 0 },
            .{ 0, 0, 255 },     .{ 255, 0, 255 }, .{ 0, 255, 255 }, .{ 255, 255, 255 },
        };
        return table[n];
    } else if (n < 232) {
        const ci = n - 16;
        const ri = ci / 36;
        const gi = (ci % 36) / 6;
        const bi = ci % 6;
        return .{ cubeVal(ri), cubeVal(gi), cubeVal(bi) };
    } else {
        const v = (n - 232) * 10 + 8;
        return .{ v, v, v };
    }
}

pub const Layer = enum(u8) {
    fg = 38,
    bg = 48,
};

fn writeFmt(out: anytype, comptime fmt: []const u8, args: anytype) !void {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return error.NoSpaceLeft;
    try out.writeAll(msg);
}

// ---- Tests ----

test "rgbTo256 pure black" {
    try std.testing.expectEqual(@as(u8, 16), rgbTo256(0, 0, 0));
}

test "rgbTo256 pure white" {
    try std.testing.expectEqual(@as(u8, 231), rgbTo256(255, 255, 255));
}

test "rgbTo256 midgray hits grayscale ramp" {
    const idx = rgbTo256(128, 128, 128);
    // Should be in grayscale range 232-255
    try std.testing.expect(idx >= 232 and idx <= 255);
    // Value should be close to 128: idx 232+12 = 244, val = 128
    try std.testing.expectEqual(@as(u8, 244), idx);
}

test "rgbTo256 saturated red" {
    // Pure red (255,0,0) → cube index 16 + 36*5 + 0 + 0 = 196
    try std.testing.expectEqual(@as(u8, 196), rgbTo256(255, 0, 0));
}

test "rgbTo256 saturated green" {
    try std.testing.expectEqual(@as(u8, 46), rgbTo256(0, 255, 0));
}

test "rgbTo256 saturated blue" {
    try std.testing.expectEqual(@as(u8, 21), rgbTo256(0, 0, 255));
}

test "rgbToBasic thresholds" {
    try std.testing.expectEqual(@as(u3, 0), rgbToBasic(0, 0, 0)); // black
    try std.testing.expectEqual(@as(u3, 7), rgbToBasic(255, 255, 255)); // white
    try std.testing.expectEqual(@as(u3, 1), rgbToBasic(255, 0, 0)); // red
    try std.testing.expectEqual(@as(u3, 2), rgbToBasic(0, 255, 0)); // green
    try std.testing.expectEqual(@as(u3, 4), rgbToBasic(0, 0, 255)); // blue
    try std.testing.expectEqual(@as(u3, 3), rgbToBasic(255, 255, 0)); // yellow
    try std.testing.expectEqual(@as(u3, 5), rgbToBasic(255, 0, 255)); // magenta
    try std.testing.expectEqual(@as(u3, 6), rgbToBasic(0, 255, 255)); // cyan
}

test "writeColor truecolor emits rgb" {
    var buf: [64]u8 = undefined;
    var out = TestBuf.init(&buf);
    try writeColor(&out, .fg, .{ .rgb = 0xff8000 }, .truecolor);
    try std.testing.expectEqualStrings(";38;2;255;128;0", out.view());
}

test "writeColor c256 converts rgb to index" {
    var buf: [64]u8 = undefined;
    var out = TestBuf.init(&buf);
    try writeColor(&out, .fg, .{ .rgb = 0xff0000 }, .c256);
    try std.testing.expectEqualStrings(";38;5;196", out.view());
}

test "writeColor basic converts rgb" {
    var buf: [64]u8 = undefined;
    var out = TestBuf.init(&buf);
    try writeColor(&out, .fg, .{ .rgb = 0xff0000 }, .basic);
    try std.testing.expectEqualStrings(";31", out.view());
}

test "writeColor none emits nothing" {
    var buf: [64]u8 = undefined;
    var out = TestBuf.init(&buf);
    try writeColor(&out, .fg, .{ .rgb = 0xff0000 }, .none);
    try std.testing.expectEqualStrings("", out.view());
}

test "writeColor basic idx passthrough for 0-7" {
    var buf: [64]u8 = undefined;
    var out = TestBuf.init(&buf);
    try writeColor(&out, .fg, .{ .idx = 3 }, .basic);
    try std.testing.expectEqualStrings(";33", out.view());
}

test "writeColor basic bg idx" {
    var buf: [64]u8 = undefined;
    var out = TestBuf.init(&buf);
    try writeColor(&out, .bg, .{ .idx = 1 }, .basic);
    try std.testing.expectEqualStrings(";41", out.view());
}

const TestBuf = @import("test_buf.zig").TestBuf;

/// A stand-in environment, so the rules are pinned on every host without
/// touching the process's own.
const FakeEnv = struct {
    var table: []const [2][]const u8 = &.{};

    fn get(key: []const u8) ?[]const u8 {
        for (table) |row| {
            if (std.mem.eql(u8, row[0], key)) return row[1];
        }
        return null;
    }

    fn probe(entries: []const [2][]const u8, windows_build: ?u32) Probe {
        table = entries;
        return .{ .get = get, .windows_build = windows_build };
    }
};

test "UX37: this Windows host answers with the console's build number" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The PEB's build number is the one `os.release()` splits into
    // `10.0.<build>`; a zero would mean the field was not read at all, and pz
    // would fall back to the environment on Windows without saying so.
    const build = hostBuildNumber() orelse return error.TestUnexpectedResult;
    try std.testing.expect(build >= 10240);
    // Windows 10 and 11 are past the 14931 truecolor floor: that is the answer
    // a Windows Terminal and a ConPTY get, whatever `TERM` a shell exported on
    // the way in says. The overrides still have the last word — a test binary
    // is often started with `NO_COLOR=1`, which is why a frame in a test keeps
    // its own depth instead of asking this.
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(.{ .windows_build = build, .get = noEnv }));
    try std.testing.expectEqual(ColorDepth.none, depthOf(.{ .windows_build = build, .get = onlyNoColor }));
}

/// A probe with an empty environment.
fn noEnv(_: []const u8) ?[]const u8 {
    return null;
}

/// A probe whose only answer is `NO_COLOR=1`.
fn onlyNoColor(key: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, key, "NO_COLOR")) "1" else null;
}

test "UX37: a Windows console from build 14931 up is truecolor without COLORTERM" {    // supports-color asks the host before it reads TERM: "Windows 10 build
    // 14931 is the first release that supports 16m/TrueColor", and 10586 the
    // first with the 256-colour cube. That is the answer a Windows Terminal and
    // a ConPTY get, and a TERM a shell exported on the way in must not
    // downgrade it.
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{}, 22621)));
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{
        .{ "TERM", "xterm-256color" },
        .{ "COLORTERM", "24bit" },
    }, 19045)));
    // `TERM=dumb` is still pi's floor, which precedes the host's answer.
    try std.testing.expectEqual(ColorDepth.none, depthOf(FakeEnv.probe(&.{.{ "TERM", "dumb" }}, 22621)));
}

test "UX37: the Windows build decides the level the way supports-color does" {
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{}, 14931)));
    try std.testing.expectEqual(ColorDepth.c256, depthOf(FakeEnv.probe(&.{}, 14930)));
    try std.testing.expectEqual(ColorDepth.c256, depthOf(FakeEnv.probe(&.{}, 10586)));
    try std.testing.expectEqual(ColorDepth.basic, depthOf(FakeEnv.probe(&.{}, 7601)));
}

test "UX37: NO_COLOR and FORCE_COLOR override the host" {
    try std.testing.expectEqual(ColorDepth.none, depthOf(FakeEnv.probe(&.{.{ "NO_COLOR", "1" }}, 22621)));
    try std.testing.expectEqual(ColorDepth.none, depthOf(FakeEnv.probe(&.{.{ "FORCE_COLOR", "0" }}, 22621)));
    try std.testing.expectEqual(ColorDepth.none, depthOf(FakeEnv.probe(&.{.{ "FORCE_COLOR", "false" }}, null)));
    try std.testing.expectEqual(ColorDepth.basic, depthOf(FakeEnv.probe(&.{.{ "FORCE_COLOR", "1" }}, null)));
    try std.testing.expectEqual(ColorDepth.c256, depthOf(FakeEnv.probe(&.{.{ "FORCE_COLOR", "2" }}, null)));
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{.{ "FORCE_COLOR", "3" }}, null)));
    // `TERM=dumb` relaxes to the floor rather than to nothing.
    try std.testing.expectEqual(ColorDepth.none, depthOf(FakeEnv.probe(&.{.{ "TERM", "dumb" }}, null)));
    try std.testing.expectEqual(ColorDepth.basic, depthOf(FakeEnv.probe(&.{
        .{ "TERM", "dumb" },
        .{ "FORCE_COLOR", "1" },
    }, null)));
}

test "UX37: COLORTERM, TERM and TERM_PROGRAM decide off Windows" {
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{.{ "COLORTERM", "truecolor" }}, null)));
    try std.testing.expectEqual(ColorDepth.basic, depthOf(FakeEnv.probe(&.{.{ "COLORTERM", "yes" }}, null)));
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{.{ "TERM", "xterm-kitty" }}, null)));
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{.{ "TERM", "wezterm" }}, null)));
    try std.testing.expectEqual(ColorDepth.c256, depthOf(FakeEnv.probe(&.{.{ "TERM", "xterm-256color" }}, null)));
    try std.testing.expectEqual(ColorDepth.c256, depthOf(FakeEnv.probe(&.{.{ "TERM", "screen-256color" }}, null)));
    try std.testing.expectEqual(ColorDepth.basic, depthOf(FakeEnv.probe(&.{.{ "TERM", "xterm" }}, null)));
    try std.testing.expectEqual(ColorDepth.basic, depthOf(FakeEnv.probe(&.{.{ "TERM", "linux" }}, null)));
    try std.testing.expectEqual(ColorDepth.none, depthOf(FakeEnv.probe(&.{.{ "TERM", "dumb" }}, null)));
    try std.testing.expectEqual(ColorDepth.c256, depthOf(FakeEnv.probe(&.{.{ "TERM_PROGRAM", "Apple_Terminal" }}, null)));
    // iTerm 3 speaks 24-bit colour, iTerm 2 the cube.
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{
        .{ "TERM_PROGRAM", "iTerm.app" },
        .{ "TERM_PROGRAM_VERSION", "3.4.19" },
    }, null)));
    try std.testing.expectEqual(ColorDepth.c256, depthOf(FakeEnv.probe(&.{
        .{ "TERM_PROGRAM", "iTerm.app" },
        .{ "TERM_PROGRAM_VERSION", "2.9.0" },
    }, null)));
    // A terminal that says nothing at all keeps pz's own answer.
    try std.testing.expectEqual(ColorDepth.truecolor, depthOf(FakeEnv.probe(&.{}, null)));
}

