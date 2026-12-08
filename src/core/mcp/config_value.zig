//! Pi 1.4.0's config value: the value of a field of an MCP server
//! definition, resolved the way Pi resolves it.
//!
//! Port of pi-coding-agent 1.4.0 `core/resolve-config-value.js`:
//! `parseConfigValueReference` (`:65-70`), `parseConfigValueTemplate`
//! (`:21-64`), `resolveTemplate` (`:83-96`), `resolveEnvConfigValue`
//! (`:71-73`) and `resolveConfigValueOrThrow` (`:199-218`).
//!
//! The MCP extension applies the rule to the `env` values of a stdio
//! server (`extensions/mcp/runtime.js:60-63`) and to the `headers` of an
//! HTTP server (`extensions/mcp/runtime.js:56`). It resolves them when the
//! server starts, not when the file is read: the transport is built when
//! the server connects (`extensions/mcp/runtime.js:51-71`), and the
//! configuration file itself is only read and validated
//! (`extensions/mcp/config.js:106-118`).
//!
//! The rule, in full:
//! - A value that starts with `!` is a command: the rest of the value is
//!   run in the shell and what it prints is the value. The command makes
//!   up the whole value (`docs/mcp.md:81`).
//! - Every other value is a template: `$NAME` and `${NAME}` are the value
//!   of the variable NAME, `$$` is a literal `$` and `$!` a literal `!`.
//! - A variable that is unset (or empty) leaves the whole value
//!   unresolved, and so does a command that fails. There is no
//!   `${NAME:-default}` form: `NAME:-default` is not a name, so that text
//!   is left as it was written.
//!
//! What the rule does not touch: `command`, `args` and `cwd` get the home
//! directory expansion of `expandHome` (`extensions/mcp/runtime.js:43-50`,
//! `:65-67`) and nothing else, and `url` is used as it was written
//! (`extensions/mcp/runtime.js:55`).

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const event_loop = @import("../event_loop.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

/// The failures a value can have. `error.OutOfMemory` is the allocator's.
pub const Error = error{
    /// A variable the value names is not set, or is set to nothing.
    UnsetVariable,
    /// The `!command` could not be run, failed, or printed nothing.
    CommandFailed,
};

/// Where a template's variables come from.
///
/// The context is the caller's: pz resolves a value against the
/// environment the server is started with, which is the environment of the
/// pz process (`pi-mcp/dist/transports/stdio.js:75` gives the server that
/// whole environment).
pub const EnvLookup = struct {
    ctx: ?*anyopaque = null,
    get: *const fn (ctx: ?*anyopaque, name: []const u8) ?[]const u8,

    /// The value of one variable, or null when it is not set.
    pub fn lookup(self: EnvLookup, name: []const u8) ?[]const u8 {
        return self.get(self.ctx, name);
    }
};

/// Runs a `!command` and returns what it printed, trimmed. Null when the
/// command could not be run, exited non-zero, printed nothing or ran past
/// its timeout.
///
/// The environment is the one the server is started with: the command is
/// part of the server's own definition, and the server sees that
/// environment.
pub const CommandRunner = *const fn (
    alloc: Allocator,
    env: *const std.process.Environ.Map,
    command: []const u8,
) Allocator.Error!?[]u8;

/// How long a `!command` may run. Pi's `execSync` has a ten second
/// timeout (`core/resolve-config-value.js:161-164`).
pub const command_timeout_ms: i64 = 10_000;

/// The most a `!command` may print. A value that is longer than this is
/// not a value: the command is refused rather than its output truncated.
pub const max_command_bytes: usize = 1024 * 1024;

/// Resolve one value of a server definition. The result is owned by the
/// caller.
///
/// A value that starts with `!` is run as a command; every other value is
/// a template. A value that cannot be resolved is an error: pi refuses to
/// start a server whose value it cannot resolve
/// (`core/resolve-config-value.js:199-218`).
pub fn resolve(
    alloc: Allocator,
    spec: []const u8,
    env: EnvLookup,
    runner: CommandRunner,
    process_env: *const std.process.Environ.Map,
) (Error || Allocator.Error)![]u8 {
    if (spec.len > 0 and spec[0] == '!') {
        // The whole value is the command: `!echo Bearer $(gh auth token)`.
        const out = (try runner(alloc, process_env, spec[1..])) orelse
            return error.CommandFailed;
        // A command that printed nothing has no value
        // (`core/resolve-config-value.js:166`).
        if (out.len == 0) return error.CommandFailed;
        return out;
    }
    return resolveTemplate(alloc, spec, env);
}

/// Expand a template. The result is owned by the caller.
fn resolveTemplate(
    alloc: Allocator,
    spec: []const u8,
    env: EnvLookup,
) (Error || Allocator.Error)![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < spec.len) {
        const dollar = std.mem.indexOfScalarPos(u8, spec, i, '$') orelse {
            try out.appendSlice(alloc, spec[i..]);
            break;
        };
        try out.appendSlice(alloc, spec[i..dollar]);
        const next = dollar + 1;
        if (next >= spec.len) {
            // A `$` at the end of the value is a literal `$`.
            try out.append(alloc, '$');
            break;
        }
        switch (spec[next]) {
            '$', '!' => {
                // `$$` is a literal `$`, `$!` a literal `!`.
                try out.append(alloc, spec[next]);
                i = next + 1;
            },
            '{' => {
                const close = std.mem.indexOfScalarPos(u8, spec, next + 1, '}') orelse {
                    // An unterminated `${` is text, not a silent empty value.
                    try out.append(alloc, '$');
                    i = next;
                    continue;
                };
                const name = spec[next + 1 .. close];
                if (isEnvName(name)) {
                    try appendVariable(alloc, &out, name, env);
                } else {
                    // Not a name: the text stays as it was written.
                    try out.appendSlice(alloc, spec[dollar .. close + 1]);
                }
                i = close + 1;
            },
            else => {
                const name = bareName(spec[next..]) orelse {
                    // A `$` that starts no name is a literal `$`.
                    try out.append(alloc, '$');
                    i = next;
                    continue;
                };
                try appendVariable(alloc, &out, name, env);
                i = next + name.len;
            },
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Appends the value of one variable. A variable that is not set leaves the
/// whole value unresolved.
fn appendVariable(
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    name: []const u8,
    env: EnvLookup,
) (Error || Allocator.Error)!void {
    const value = env.lookup(name) orelse return error.UnsetVariable;
    // An empty value is an unset variable: pi reads the environment with
    // `env?.[name] || process.env[name] || undefined`
    // (`core/resolve-config-value.js:71-73`), so an empty string is no
    // value at all.
    if (value.len == 0) return error.UnsetVariable;
    try out.appendSlice(alloc, value);
}

/// True when `name` is a portable environment variable name:
/// `/^[A-Za-z_][A-Za-z0-9_]*$/` (`core/resolve-config-value.js:9`).
fn isEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// The name a bare `$NAME` names: the longest `/^[A-Za-z_][A-Za-z0-9_]*/`
/// prefix of `text` (`core/resolve-config-value.js:10`).
fn bareName(text: []const u8) ?[]const u8 {
    if (text.len == 0) return null;
    if (!std.ascii.isAlphabetic(text[0]) and text[0] != '_') return null;
    var n: usize = 1;
    while (n < text.len and (std.ascii.isAlphanumeric(text[n]) or text[n] == '_')) n += 1;
    return text[0..n];
}

/// Pi's `!command`: the value is run in the shell and what it prints is
/// the value (`core/resolve-config-value.js:159-171`, `execSync`).
///
/// The command runs in the platform shell — `/bin/sh -c` on POSIX,
/// `cmd.exe /d /s /c` on Windows — the way pi's `execSync` runs it, with
/// the environment of the server, its standard error ignored and its
/// standard output trimmed. A command that cannot be run, exits non-zero,
/// prints nothing or runs past the timeout has no value.
pub fn runShell(
    alloc: Allocator,
    env: *const std.process.Environ.Map,
    command: []const u8,
) Allocator.Error!?[]u8 {
    return runShellWithin(alloc, env, command, command_timeout_ms);
}

/// The same, with the deadline the caller names. The deadline is what
/// keeps a command that never ends from holding the start-up.
pub fn runShellWithin(
    alloc: Allocator,
    env: *const std.process.Environ.Map,
    command: []const u8,
    timeout_ms: i64,
) Allocator.Error!?[]u8 {
    if (command.len == 0) return null;
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd", "/d", "/s", "/c", command }
    else
        &.{ "/bin/sh", "-c", command };

    var child = std.process.spawn(iog.get(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
        .environ_map = env,
    }) catch return null;
    // The command is ours until it has been waited for: every way out of
    // this function that does not wait for it kills it first, so a command
    // that hangs or fails leaves no process behind.
    var waited = false;
    defer if (!waited) stopChild(&child);

    var stdout = child.stdout orelse return null;
    child.stdout = null;
    defer stdout.close(iog.get());

    // The output is read through the event loop, so a command that prints
    // nothing and never exits cannot hold pz's start-up: the deadline ends
    // the wait and the command is killed.
    if (builtin.os.tag != .windows) setNonblock(stdout.handle) catch return null;
    var el = event_loop.EventLoop.init() catch return null;
    defer el.deinit();
    el.register(stdout.handle, .read) catch return null;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    const deadline = monoMs() + timeout_ms;
    var scratch: [4096]u8 = undefined;
    while (true) {
        const now = monoMs();
        if (now >= deadline) return null;
        var ev_buf: [event_loop.max_events]event_loop.Event = undefined;
        const events = el.wait(@intCast(@min(deadline - now, poll_ms)), &ev_buf) catch return null;
        var readable = false;
        for (events) |ev| {
            if (ev.fd == stdout.handle and ev.readable) readable = true;
        }
        if (!readable) continue;
        const n = el.bridgeRead(stdout.handle, &scratch) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return null,
        };
        // Zero bytes is the end of the output.
        if (n == 0) break;
        if (out.items.len + n > max_command_bytes) return null;
        try out.appendSlice(alloc, scratch[0..n]);
    }

    const term = child.wait(iog.get()) catch return null;
    waited = true;
    const code: u8 = switch (term) {
        .exited => |status| status,
        else => return null,
    };
    if (code != 0) return null;
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try alloc.dupe(u8, trimmed);
}

/// Kills the command and reaps it, so that no process is left behind.
fn stopChild(child: *std.process.Child) void {
    if (builtin.os.tag == .windows) {
        // `Child.kill` terminates the process, waits for it and closes the
        // handle; a `wait` after it trips an assertion in the stdlib.
        child.kill(iog.get());
        return;
    }
    const id = child.id orelse return;
    child.kill(iog.get());
    var status: i32 = 0;
    _ = std.c.waitpid(id, &status, 0);
}

/// Puts the pipe in non-blocking mode, so a read that finds nothing is a
/// `WouldBlock` and not a wait.
fn setNonblock(fd: std.posix.fd_t) !void {
    const flags_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    switch (std.posix.errno(flags_rc)) {
        .SUCCESS => {
            const flags: c_int = @intCast(flags_rc);
            const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                else => |err| return std.posix.unexpectedErrno(err),
            }
        },
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

/// Monotonic milliseconds. A deadline must not move with the wall clock.
fn monoMs() i64 {
    const ns = std.Io.Clock.now(.awake, iog.get()).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

/// The event-loop slice while waiting for the command's output.
const poll_ms: i64 = 10;

// ── Tests ──────────────────────────────────────────────────────────────

/// The environment of the tests: `TOKEN` and `HOST` are set, `EMPTY` is
/// set to nothing, every other name is unset. No test reads the real
/// environment.
fn testEnv(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
    _ = ctx;
    if (std.mem.eql(u8, name, "TOKEN")) return "tok-1";
    if (std.mem.eql(u8, name, "HOST")) return "example.test";
    if (std.mem.eql(u8, name, "EMPTY")) return "";
    return null;
}

/// The command runner of the tests: `print-secret` prints a value,
/// `silent` prints nothing, every other command fails.
fn testRunner(
    alloc: Allocator,
    env: *const std.process.Environ.Map,
    command: []const u8,
) Allocator.Error!?[]u8 {
    _ = env;
    if (std.mem.eql(u8, command, "print-secret")) return try alloc.dupe(u8, "from-command");
    if (std.mem.eql(u8, command, "silent")) return try alloc.dupe(u8, "");
    return null;
}

/// Resolves one value the way the server start does.
fn resolveFor(alloc: Allocator, spec: []const u8) ![]u8 {
    var process_env = std.process.Environ.Map.init(alloc);
    defer process_env.deinit();
    return resolve(alloc, spec, .{ .get = testEnv }, &testRunner, &process_env);
}

test "MCP-ENVX a braced name is the value of the variable" {
    const value = try resolveFor(testing.allocator, "Bearer ${TOKEN}");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("Bearer tok-1", value);
}

test "MCP-ENVX a bare name is the value of the variable" {
    const value = try resolveFor(testing.allocator, "$TOKEN");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("tok-1", value);
}

test "MCP-ENVX a bare name ends at the first character that is not one" {
    const value = try resolveFor(testing.allocator, "$HOST:8080");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("example.test:8080", value);
}

test "MCP-ENVX a value that is not a template is itself" {
    const value = try resolveFor(testing.allocator, "plain value");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("plain value", value);
}

test "MCP-ENVX an empty value is an empty value" {
    const value = try resolveFor(testing.allocator, "");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("", value);
}

test "MCP-ENVX an unset variable leaves the value unresolved" {
    try testing.expectError(error.UnsetVariable, resolveFor(testing.allocator, "${MISSING}"));
    try testing.expectError(error.UnsetVariable, resolveFor(testing.allocator, "$MISSING"));
    // One unset variable is enough: the whole value is unresolved.
    try testing.expectError(error.UnsetVariable, resolveFor(testing.allocator, "a-${TOKEN}-${MISSING}"));
}

test "MCP-ENVX an empty variable is an unset variable" {
    try testing.expectError(error.UnsetVariable, resolveFor(testing.allocator, "${EMPTY}"));
}

test "MCP-ENVX a name that is not a name stays as it was written" {
    // There is no `${NAME:-default}` form: the text is left alone.
    const value = try resolveFor(testing.allocator, "${TOKEN:-fallback}");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("${TOKEN:-fallback}", value);

    const spaced = try resolveFor(testing.allocator, "${A B}");
    defer testing.allocator.free(spaced);
    try testing.expectEqualStrings("${A B}", spaced);

    const digit = try resolveFor(testing.allocator, "${1TOKEN}");
    defer testing.allocator.free(digit);
    try testing.expectEqualStrings("${1TOKEN}", digit);
}

test "MCP-ENVX a dollar that starts no name is a literal dollar" {
    const value = try resolveFor(testing.allocator, "100$ and $1TOKEN");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("100$ and $1TOKEN", value);
}

test "MCP-ENVX an unterminated brace is text" {
    const value = try resolveFor(testing.allocator, "${TOKEN");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("${TOKEN", value);
}

test "MCP-ENVX a doubled dollar and a dollar bang are literals" {
    const value = try resolveFor(testing.allocator, "a$$b$!c");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("a$b!c", value);
}

test "MCP-ENVX a command is run and what it prints is the value" {
    const value = try resolveFor(testing.allocator, "!print-secret");
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("from-command", value);
}

test "MCP-ENVX a command that fails has no value" {
    try testing.expectError(error.CommandFailed, resolveFor(testing.allocator, "!fail"));
    // A command that prints nothing has no value either.
    try testing.expectError(error.CommandFailed, resolveFor(testing.allocator, "!silent"));
    // A bare `!` is a command with nothing in it.
    try testing.expectError(error.CommandFailed, resolveFor(testing.allocator, "!"));
}

test "MCP-ENVX the shell runs the command and prints what it says" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var process_env = std.process.Environ.Map.init(testing.allocator);
    defer process_env.deinit();
    try process_env.put("PZ_MCP_ENVX", "from-the-environment");

    const printed = (try runShell(testing.allocator, &process_env, "printf %s \"$PZ_MCP_ENVX\"")) orelse
        return error.TestUnexpectedResult;
    defer testing.allocator.free(printed);
    try testing.expectEqualStrings("from-the-environment", printed);

    // The output is trimmed, like pi's `execSync` output.
    const trimmed = (try runShell(testing.allocator, &process_env, "printf '  value\\n'")) orelse
        return error.TestUnexpectedResult;
    defer testing.allocator.free(trimmed);
    try testing.expectEqualStrings("value", trimmed);
}

test "MCP-ENVX a command that fails in the shell has no value" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var process_env = std.process.Environ.Map.init(testing.allocator);
    defer process_env.deinit();

    // A command that exits non-zero has no value.
    try testing.expect((try runShell(testing.allocator, &process_env, "exit 3")) == null);
    // A command that prints nothing has no value.
    try testing.expect((try runShell(testing.allocator, &process_env, "true")) == null);
}

test "MCP-ENVX a command that never ends has no value and is killed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var process_env = std.process.Environ.Map.init(testing.allocator);
    defer process_env.deinit();

    // The deadline ends the wait: the command is killed and the value is
    // unresolved, so a `!command` cannot hold the start-up for ever.
    const started = monoMs();
    try testing.expect((try runShellWithin(testing.allocator, &process_env, "sleep 30", 500)) == null);
    try testing.expect(monoMs() - started < 5000);
}
