//! The stub command a test installs where pz expects a program: the `mstore`
//! binary of the owner's profile, the `python` interpreter of the shared
//! memory service.
//!
//! On Windows the stub is the `stub-cli` executable the build produces,
//! copied into the test's own directory under the name of the command it
//! stands for (`mstore.exe`, `python.exe`), with a sidecar file next to it
//! that says what it does. On POSIX the stub is a `#!/bin/sh` script with the
//! same behaviour, so one test runs on both platforms.
//!
//! The stub records the argv it was given in a log file, prints a canned
//! reply and exits with a chosen code. That is what the P05 (`memory`) and
//! P13 (`sleep_time`) tests need: the argv is the evidence, the reply is the
//! payload the tool shapes, and the exit code is the failure the tool has to
//! report.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");

/// How the argv is recorded in the log file.
pub const LogFormat = enum {
    /// One argument after another, each ended by a NUL byte: what the POSIX
    /// stub writes with `printf '%s\0' "$@"`.
    nul,
    /// One line: every argument joined by a space, what the POSIX stub writes
    /// with `printf '%s\n' "$*"`.
    joined,
};

/// What the stub does when it runs.
pub const Spec = struct {
    /// The code the stub ends with.
    exit_code: i32 = 0,
    /// The bytes the stub prints on stdout.
    stdout: []const u8 = "",
    /// The bytes the stub prints on stderr.
    stderr: []const u8 = "",
    /// How long the stub stays alive before it exits (0: it exits at once).
    sleep_ms: u64 = 0,
    /// How the argv is recorded in the log file.
    log_format: LogFormat = .nul,
};

/// The name of the stub file for a command: `mstore` on POSIX, `mstore.exe` on
/// Windows, where only an executable can be started without a shell.
pub fn stubFileName(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (builtin.os.tag == .windows) return std.fmt.allocPrint(alloc, "{s}.exe", .{name});
    return alloc.dupe(u8, name);
}

/// Installs the stub for a command in `dir`.
///
/// * `dir` is the directory the stub file and its sidecar are written to,
/// * `dir_abs` is that directory's absolute path (the sidecar names the
///   files it reads by their absolute path),
/// * `stub_exe` is the absolute path of the `stub-cli` executable the build
///   produced (Windows only; POSIX writes a shell script instead),
/// * `log_path` is the absolute path of the file the argv is recorded in.
pub fn install(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
    dir_abs: []const u8,
    name: []const u8,
    stub_exe: []const u8,
    log_path: []const u8,
    spec: Spec,
) !void {
    if (builtin.os.tag == .windows) {
        const file_name = try stubFileName(alloc, name);
        defer alloc.free(file_name);
        const target = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ sub_path, std.fs.path.sep, file_name });
        defer alloc.free(target);
        try copyExecutable(alloc, dir, target, stub_exe);
    }
    try update(alloc, dir, sub_path, dir_abs, name, log_path, spec);
}

/// Writes what the stub does: the files it prints and the sidecar (or the
/// shell script) that says so.
///
/// The executable itself is not touched: only its behaviour changes.
pub fn update(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
    dir_abs: []const u8,
    name: []const u8,
    log_path: []const u8,
    spec: Spec,
) !void {
    // The reply the stub prints, and the file the sidecar names it by.
    const out_name = try std.fmt.allocPrint(alloc, "{s}.out", .{name});
    defer alloc.free(out_name);
    const err_name = try std.fmt.allocPrint(alloc, "{s}.err", .{name});
    defer alloc.free(err_name);
    const out_path = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ sub_path, std.fs.path.sep, out_name });
    defer alloc.free(out_path);
    const err_path = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ sub_path, std.fs.path.sep, err_name });
    defer alloc.free(err_path);
    try iog.writeFile(dir, out_path, spec.stdout);
    try iog.writeFile(dir, err_path, spec.stderr);

    // The absolute paths of the two files: the stub is started with the
    // working directory of the test process, not with the fixture's.
    const out_abs = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ dir_abs, std.fs.path.sep, out_name });
    defer alloc.free(out_abs);
    const err_abs = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ dir_abs, std.fs.path.sep, err_name });
    defer alloc.free(err_abs);

    if (builtin.os.tag == .windows) {
        const format = if (spec.log_format == .joined) "joined" else "nul";
        const conf = try std.fmt.allocPrint(alloc,
            \\log={s}
            \\format={s}
            \\out={s}
            \\err={s}
            \\exit={d}
            \\sleep_ms={d}
            \\
        , .{ log_path, format, out_abs, err_abs, spec.exit_code, spec.sleep_ms });
        defer alloc.free(conf);
        const conf_path = try std.fmt.allocPrint(alloc, "{s}{c}{s}.conf", .{ sub_path, std.fs.path.sep, name });
        defer alloc.free(conf_path);
        try iog.writeFile(dir, conf_path, conf);
        return;
    }

    // POSIX: the same behaviour as a shell script.
    const file_name = try stubFileName(alloc, name);
    defer alloc.free(file_name);
    const seconds = (spec.sleep_ms + 999) / 1000;
    const sleep_line = if (seconds == 0)
        ""
    else
        try std.fmt.allocPrint(alloc, "sleep {d}", .{seconds});
    defer if (sleep_line.len != 0) alloc.free(sleep_line);
    const record = if (spec.log_format == .joined)
        "printf '%s\\n' \"$*\""
    else
        "printf '%s\\0' \"$@\"";
    const script = try std.fmt.allocPrint(alloc,
        \\#!/bin/sh
        \\{s} >> "{s}"
        \\cat "{s}"
        \\cat "{s}" >&2
        \\{s}
        \\exit {d}
        \\
    , .{ record, log_path, out_abs, err_abs, sleep_line, spec.exit_code });
    defer alloc.free(script);
    const script_path = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ sub_path, std.fs.path.sep, file_name });
    defer alloc.free(script_path);
    try iog.writeFile(dir, script_path, script);
    var file = try dir.openFile(iog.get(), script_path, .{ .mode = .read_write });
    defer file.close(iog.get());
    try file.setPermissions(iog.get(), @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(0o755)))));
}

/// Copies the stub executable into the test's directory under `file_name`.
///
/// The copy is what makes one directory hold several stubs: each copy has
/// its own sidecar, so the two stubs of a test (the `mstore` binary and the
/// `python` interpreter) keep their own log file and their own behaviour.
fn copyExecutable(alloc: std.mem.Allocator, dir: std.Io.Dir, file_name: []const u8, stub_exe: []const u8) !void {
    const source = iog.openFileAbsolute(stub_exe, .{}) catch return error.StubExecutableMissing;
    defer iog.close(source);
    const bytes = try iog.readFileAllocHandle(alloc, source, 256 * 1024 * 1024);
    defer alloc.free(bytes);
    try iog.writeFile(dir, file_name, bytes);
}
