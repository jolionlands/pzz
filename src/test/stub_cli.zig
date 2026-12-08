//! Test stub: the command pz runs when a test needs one — the `mstore`
//! binary of the owner's profile, the `python` interpreter of the shared
//! memory service.
//!
//! The stub records the argv it was given, prints a canned reply and exits
//! with a chosen code, so a test can prove what pz asked a command to do.
//!
//! What it does comes from a sidecar file next to the executable, so one
//! directory can hold several stubs with different behaviour: the sidecar of
//! `mstore.exe` is `mstore.conf`, next to it. The file holds `key=value` lines:
//!
//!   log=<path>      the file the argv is appended to
//!   format=nul      the argv is recorded NUL separated (the default)
//!   format=joined   the argv is recorded as one line of space-joined
//!                   arguments, the way a `#!/bin/sh` stub records it
//!   out=<path>      the file whose bytes go to stdout
//!   err=<path>      the file whose bytes go to stderr
//!   exit=<n>        the exit code (0)
//!   sleep_ms=<n>    how long the stub stays alive before it exits (0)
//!
//! A missing sidecar means: nothing recorded, nothing printed, exit 0.
//!
//! The sidecar is read from the executable's own directory, not from the
//! environment: the environment of the child is the environment of the test
//! process, so it cannot tell two stubs of one test apart.
const std = @import("std");
const iog = @import("iog");

/// How the argv is recorded in the log.
const Format = enum {
    /// One argument after another, each ended by a NUL byte.
    nul,
    /// One line: every argument joined by a space.
    joined,
};

/// The sidecar's settings.
const Conf = struct {
    log: ?[]const u8 = null,
    format: Format = .nul,
    out: ?[]const u8 = null,
    err: ?[]const u8 = null,
    exit_code: u8 = 0,
    sleep_ms: u64 = 0,
};

/// One `key=value` line of the sidecar.
const Pair = struct { key: []const u8, value: []const u8 };

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    iog.init(init.io);

    const argv = try init.minimal.args.toSlice(alloc);
    const self_path = try iog.selfExePathAlloc(alloc);
    const conf = try loadConf(alloc, self_path);

    if (conf.log) |path| try record(alloc, path, conf.format, argv);
    if (conf.out) |path| try printFile(path, false);
    if (conf.err) |path| try printFile(path, true);
    if (conf.sleep_ms != 0) try iog.sleepNs(conf.sleep_ms * std.time.ns_per_ms);
    std.process.exit(conf.exit_code);
}

/// The sidecar next to this executable, or the defaults when there is none.
fn loadConf(alloc: std.mem.Allocator, self_path: []const u8) !Conf {
    const dir = std.fs.path.dirname(self_path) orelse ".";
    const stem = std.fs.path.stem(std.fs.path.basename(self_path));
    const path = try std.fmt.allocPrint(alloc, "{s}{c}{s}.conf", .{ dir, std.fs.path.sep, stem });
    const file = iog.openFileAbsolute(path, .{}) catch return .{};
    defer iog.close(file);
    const text = try iog.readFileAllocHandle(alloc, file, 64 * 1024);

    var pairs: [16]Pair = undefined;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        if (count == pairs.len) break;
        pairs[count] = .{ .key = trimmed[0..eq], .value = trimmed[eq + 1 ..] };
        count += 1;
    }

    var conf: Conf = .{};
    for (pairs[0..count]) |pair| {
        if (std.mem.eql(u8, pair.key, "log")) {
            conf.log = pair.value;
        } else if (std.mem.eql(u8, pair.key, "format")) {
            conf.format = if (std.mem.eql(u8, pair.value, "joined")) .joined else .nul;
        } else if (std.mem.eql(u8, pair.key, "out")) {
            conf.out = pair.value;
        } else if (std.mem.eql(u8, pair.key, "err")) {
            conf.err = pair.value;
        } else if (std.mem.eql(u8, pair.key, "exit")) {
            conf.exit_code = std.fmt.parseInt(u8, pair.value, 10) catch 0;
        } else if (std.mem.eql(u8, pair.key, "sleep_ms")) {
            conf.sleep_ms = std.fmt.parseInt(u64, pair.value, 10) catch 0;
        }
    }
    return conf;
}

/// Appends the argv to the log file. The log is read and written whole: it
/// holds a handful of arguments, and the file stays the one the test reads.
fn record(alloc: std.mem.Allocator, path: []const u8, format: Format, argv: []const []const u8) !void {
    var text: std.ArrayList(u8) = .empty;
    if (iog.openFileAbsolute(path, .{})) |file| {
        defer iog.close(file);
        const old = try iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
        try text.appendSlice(alloc, old);
    } else |_| {}
    const args = if (argv.len > 1) argv[1..] else argv[0..0];
    switch (format) {
        .nul => for (args) |arg| {
            try text.appendSlice(alloc, arg);
            try text.append(alloc, 0);
        },
        .joined => {
            for (args, 0..) |arg, index| {
                if (index != 0) try text.append(alloc, ' ');
                try text.appendSlice(alloc, arg);
            }
            try text.append(alloc, '\n');
        },
    }
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer iog.close(file);
    try iog.fileWriteAll(file, text.items);
}

/// Writes a file's bytes to stdout or to stderr.
fn printFile(path: []const u8, to_stderr: bool) !void {
    const file = iog.openFileAbsolute(path, .{}) catch return;
    defer iog.close(file);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = iog.fileRead(file, &buf) catch return;
        if (n == 0) break;
        if (to_stderr) {
            try iog.stderrWrite(buf[0..n]);
        } else {
            try iog.stdoutWrite(buf[0..n]);
        }
    }
}
