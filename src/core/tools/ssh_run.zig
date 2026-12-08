//! Row P14 (`P14-SSH`): the owner's Pi extension tool `ssh_run`, native.
//!
//! Pi cannot run TypeScript extensions in pz, so an extension tool is ported to
//! Zig and published under the same public name. The captured inventory is the
//! only source for what the tool is: the Pi profile inventory records row
//! P14 (`ssh_run.ts` registers `ssh_run`) and the tool's TypeBox schema is
//! `plugin:ssh_run.ts:SshRunParams` of `pi_args_reference.json`:
//!
//! ```json
//! {"type":"object","required":["host","command"],"properties":{
//!   "host":{"type":"string","description":"SSH Host alias from ~/.ssh/config"},
//!   "command":{"type":"string","description":"Shell command to execute on the remote host"},
//!   "cwd":{"type":"string","description":"Remote working directory; prepends `cd <cwd> && `"},
//!   "timeout_ms":{"type":"number","description":"Timeout in milliseconds (default 60000, max 600000)","default":60000},
//!   "confirm":{"type":"boolean","description":"If true (default), prompt before running destructive commands","default":true}}}
//! ```
//!
//! `schema_json` below is those bytes. The inventory records no top-level tool
//! description, so `description` states only what the captured fields say (the
//! host alias, the command, the `cwd` prefix, the timeout bounds and the confirm
//! flag) and nothing about behavior the inventory does not capture.
//!
//! The port runs the system SSH client the way Pi's own shell tools run a
//! program: the host and the command are two argv elements of `ssh`, never text
//! handed to a local shell (`/bin/sh -c` on POSIX, `cmd.exe` on Windows). The
//! client is `ssh` on POSIX and the OpenSSH client (`ssh.exe`) on Windows, taken
//! from the injected PATH in the order the PATH lists it.
//!
//! Output is bounded the way Pi's `bash` bounds it (`pi_exec.truncateTail`: the
//! last 2000 lines or 50KB, whichever is hit first) and the run itself stops at
//! `stream_cap_bytes` so a runaway command cannot exhaust memory. An Esc/abort
//! and the `timeout_ms` deadline both kill the client through
//! `pi_proc.runStreaming`, which polls the cancellation source every ~50 ms and
//! terminates the child on Windows (`NtTerminateProcess`) as well as elsewhere.
//!
//! `confirm` (default true) asks before a destructive remote command, through
//! Pi's `ctx.ui.confirm(title, message)` (`plugin.Confirm`). The question names
//! the host and the exact remote command — the effect the user is approving —
//! and a "no" is the tool's own refusal text, with nothing started.
//!
//! Pi's extension UI decides what a confirm returns, and pz matches it in both
//! directions: in the TUI the question is the existing approval overlay
//! (`ctx.ui.confirm` → the user), and in `-p`/`--mode json` the run has no UI,
//! `ctx.hasUI` is false and `ctx.ui.confirm` resolves to `false`
//! (`pi-coding-agent/dist/core/extensions/runner.js:132-134` `noOpUIContext`,
//! `:404-405` `hasUI`). So a destructive remote command in print mode is
//! answered "no" and refuses; it never runs unasked. The alternative branch an
//! extension could take — `if (!ctx.hasUI) run()` — is not captured for
//! `ssh_run.ts` (the inventory holds the schema only), so pz follows the
//! boolean Pi's own UI API returns.
//!
//! Documented divergences from the extension (each covered by a test):
//! * The extension's own destructive-command list and refusal wording were
//!   never captured (the inventory records the schema, not the bytes). pz's
//!   rule is `isDestructive` below; the refusal is `refusalAlloc`.
//! * The client is started with stdin closed, so a host that would ask for a
//!   password fails instead of waiting for one; the extension had a terminal.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const pi_args = @import("pi_args.zig");
const pi_exec = @import("pi_exec.zig");
const pi_proc = @import("pi_proc.zig");
const plugin = @import("plugin.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const is_windows = builtin.os.tag == .windows;

/// The exact public tool name of the extension.
pub const name: []const u8 = "ssh_run";

/// The extension file that registers it. `plugin.Spec.Ext.unpinned`: the
/// inventory records this name and the tool schema, never the source bytes, so
/// there is no sha256 to pin the match to.
pub const extension_file: []const u8 = "ssh_run.ts";

/// The client program the tool runs: `ssh` on POSIX, the OpenSSH client on
/// Windows (whose executable carries `.exe`).
pub const exe_name: []const u8 = if (is_windows) "ssh.exe" else "ssh";

/// What the captured schema says the tool does, and nothing else.
pub const description: []const u8 =
    "Run a shell command on a remote host over SSH. `host` is an SSH Host alias from ~/.ssh/config " ++
    "and `command` is the shell command to execute on the remote host, passed to the system SSH " ++
    "client as its own arguments (no local shell). An optional `cwd` is the remote working directory " ++
    "and is prepended as `cd <cwd> && `. `timeout_ms` is the timeout in milliseconds (default 60000, " ++
    "max 600000), and `confirm` (default true) asks for a prompt before running destructive commands.";

/// `plugin:ssh_run.ts:SshRunParams`, `JSON.stringify` of the TypeBox schema, key
/// order as the inventory captured it (`type`, `required`, `properties`; within
/// a property `type`, `description`, `default`).
pub const schema_json: []const u8 =
    \\{"type":"object","required":["host","command"],"properties":{"host":{"type":"string","description":"SSH Host alias from ~/.ssh/config"},"command":{"type":"string","description":"Shell command to execute on the remote host"},"cwd":{"type":"string","description":"Remote working directory; prepends `cd <cwd> && `"},"timeout_ms":{"type":"number","description":"Timeout in milliseconds (default 60000, max 600000)","default":60000},"confirm":{"type":"boolean","description":"If true (default), prompt before running destructive commands","default":true}}}
;

pub const default_timeout_ms: f64 = 60000;
pub const max_timeout_ms: f64 = 600000;

/// Pi's `bash` output bound (`pi_exec.default_max_lines`, `default_max_bytes`).
pub const max_output_lines: usize = pi_exec.default_max_lines;
pub const max_output_bytes: usize = pi_exec.default_max_bytes;

/// How much of a command's stdout this tool holds while it runs. A longer
/// stream is stopped and reported as truncated instead of growing without
/// bound (Pi's `bash` spills to a temp file; this tool keeps no file).
pub const stream_cap_bytes: usize = 8 * 1024 * 1024;

pub const spec: plugin.Spec = .{
    .name = name,
    .label = "SSH",
    .description = description,
    .schema_json = schema_json,
    .ext = .{ .unpinned = .{ .name = extension_file } },
    // Pi's Plan mode calls `setActiveTools(["read","bash","grep","find","ls"])`,
    // which deactivates every extension tool.
    .plan = false,
    // It opens a connection to another host: `--offline` removes it.
    .network = true,
    .handler = execute,
};

// ---------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------

/// The validated arguments of one call.
pub const Args = struct {
    host: []const u8,
    command: []const u8,
    cwd: ?[]const u8 = null,
    /// 0 means no deadline: only an abort ends the run.
    timeout_ms: f64 = default_timeout_ms,
    confirm: bool = true,

    pub fn timeoutValue(self: Args) i64 {
        return @intFromFloat(@floor(self.timeout_ms));
    }
};

pub const ArgsError = error{InvalidArgs};

/// The arguments the loop validated. The handler still refuses a shape the
/// schema does not allow, so a caller that skips validation cannot smuggle one.
pub fn parseArgs(args: Value) ArgsError!Args {
    if (args != .object) return error.InvalidArgs;
    const host = args.object.get("host") orelse return error.InvalidArgs;
    if (host != .string) return error.InvalidArgs;
    const command = args.object.get("command") orelse return error.InvalidArgs;
    if (command != .string) return error.InvalidArgs;
    var out: Args = .{ .host = host.string, .command = command.string };
    if (args.object.get("cwd")) |cwd| switch (cwd) {
        .null => {},
        .string => |text| out.cwd = text,
        else => return error.InvalidArgs,
    };
    if (args.object.get("timeout_ms")) |raw| out.timeout_ms = try timeoutMs(raw);
    if (args.object.get("confirm")) |raw| switch (raw) {
        .null => {},
        .bool => |flag| out.confirm = flag,
        else => return error.InvalidArgs,
    };
    return out;
}

/// `timeout_ms` as the schema describes it: milliseconds, default 60000, max
/// 600000. A value that is not positive disables the deadline.
fn timeoutMs(value: Value) ArgsError!f64 {
    const number: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidArgs,
        else => return error.InvalidArgs,
    };
    if (!std.math.isFinite(number)) return error.InvalidArgs;
    if (number <= 0) return 0;
    return @min(number, max_timeout_ms);
}

// ---------------------------------------------------------------------------
// The remote command and the client argv
// ---------------------------------------------------------------------------

/// The command the remote shell runs: `cwd` is prepended as `cd <cwd> && `, with
/// the directory quoted for the remote POSIX shell when it needs quoting.
pub fn remoteCommand(alloc: Allocator, parsed: Args) Allocator.Error![]u8 {
    const cwd = parsed.cwd orelse return alloc.dupe(u8, parsed.command);
    const quoted = try posixQuote(alloc, cwd);
    defer alloc.free(quoted);
    return std.mem.concat(alloc, u8, &.{ "cd ", quoted, " && ", parsed.command });
}

/// `dir` as one POSIX shell word: unchanged when it holds no character the shell
/// would act on, else single-quoted with `'` written as `'\''`.
pub fn posixQuote(alloc: Allocator, dir: []const u8) Allocator.Error![]u8 {
    var safe = dir.len > 0;
    for (dir) |c| {
        const plain = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '/' or c == '~' or c == '+' or c == ':' or c == ',' or c == '@' or c == '%';
        if (!plain) {
            safe = false;
            break;
        }
    }
    if (safe) return alloc.dupe(u8, dir);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (dir) |c| {
        if (c == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, c);
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

/// One call's argv: the client, the host and the command, each its own element.
/// The returned slice and its elements borrow `ssh_path`, `host` and `remote`.
pub fn buildArgv(alloc: Allocator, ssh_path: []const u8, host: []const u8, remote: []const u8) Allocator.Error![]const []const u8 {
    const argv = try alloc.alloc([]const u8, 3);
    argv[0] = ssh_path;
    argv[1] = host;
    argv[2] = remote;
    return argv;
}

/// The absolute path of the SSH client, from the PATH in the order it lists the
/// entries. A relative or empty entry is skipped: it would name a file in a
/// directory the run does not control. Null when no entry holds the client.
pub fn locateSsh(alloc: Allocator, path_env: ?[]const u8) Allocator.Error!?[]u8 {
    const value = path_env orelse return null;
    var it = std.mem.splitScalar(u8, value, if (is_windows) ';' else ':');
    while (it.next()) |raw| {
        const entry = if (is_windows) std.mem.trim(u8, raw, "\"") else raw;
        if (entry.len == 0 or !isAbsolute(entry)) continue;
        const candidate = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ std.mem.trimEnd(u8, entry, "/\\"), std.fs.path.sep, exe_name });
        if (exists(candidate)) return candidate;
        alloc.free(candidate);
    }
    return null;
}

fn isAbsolute(path: []const u8) bool {
    if (is_windows) {
        if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
        return path.len >= 2 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/');
    }
    return path[0] == '/';
}

fn exists(path: []const u8) bool {
    const stat = iog.statFile(iog.cwd(), path) catch return false;
    return stat.kind != .directory;
}

// ---------------------------------------------------------------------------
// The effect pz shows: host and command, never a bare tool name
// ---------------------------------------------------------------------------

/// The remote effect of a call, as pz's policy shows a `bash` command
/// (`core.loop.approvalSummaryAlloc` renders ``bash `<cmd>` ``, and a
/// `core.policy` rule matches that text).
pub fn approvalTextAlloc(alloc: Allocator, host: []const u8, remote: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "ssh {s} `{s}`", .{ host, remote });
}

/// `approvalTextAlloc` into a fixed buffer, cut at a UTF-8 boundary when the
/// text does not fit (`runtime.toolPolicyPath`). An empty string when the buffer
/// cannot hold even one byte.
pub fn effectText(buf: []u8, host: []const u8, remote: []const u8) []const u8 {
    if (buf.len == 0) return buf[0..0];
    const text = std.fmt.bufPrint(buf, "ssh {s} `{s}`", .{ host, remote }) catch {
        // Drop the incomplete character the cut left: its continuation bytes,
        // then the lead byte that has no continuation any more.
        var end = buf.len;
        while (end > 0 and (buf[end - 1] & 0xc0) == 0x80) end -= 1;
        if (end > 0 and (buf[end - 1] & 0xc0) == 0xc0) end -= 1;
        return buf[0..end];
    };
    return text;
}

/// The remote effect of a `ssh_run` call from its argument JSON: the host, the
/// command the remote shell runs, and their one-line text. Null when the JSON
/// is not `ssh_run`'s shape (pz then keeps its tool-name text).
pub const Effect = struct {
    alloc: Allocator,
    host: []u8,
    remote: []u8,
    text: []u8,

    pub fn deinit(self: Effect) void {
        self.alloc.free(self.host);
        self.alloc.free(self.remote);
        self.alloc.free(self.text);
    }
};

pub fn effectAlloc(alloc: Allocator, args_json: []const u8) Allocator.Error!?Effect {
    if (args_json.len == 0) return null;
    const parsed = std.json.parseFromSlice(Value, alloc, args_json, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const args = parseArgs(parsed.value) catch return null;
    const host = try alloc.dupe(u8, args.host);
    errdefer alloc.free(host);
    const remote = try remoteCommand(alloc, args);
    errdefer alloc.free(remote);
    const text = try approvalTextAlloc(alloc, host, remote);
    return .{ .alloc = alloc, .host = host, .remote = remote, .text = text };
}

// ---------------------------------------------------------------------------
// When the tool asks: `confirm`, the destructive rule, and the refusal
// ---------------------------------------------------------------------------

/// The title of Pi's `ctx.ui.confirm` for one call. The message carries the
/// remote effect (`approvalTextAlloc`: the host and the exact command).
pub const confirm_title: []const u8 = "Run SSH command?";

/// The refusal a denied confirmation returns: the extension's answer to Pi's
/// `confirm` resolving to `false`. The extension's own bytes were never
/// captured, so the wording is pz's; the effect it names is the extension's.
pub fn refusalAlloc(alloc: Allocator, host: []const u8, remote: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "Cancelled by user: ssh {s} `{s}`", .{ host, remote });
}

/// The remote words pz treats as destructive wherever they appear: removal,
/// overwriting, and the things that stop or lock down a host. pz's own rule —
/// `ssh_run.ts`'s list was never captured, only its schema. Matching is broad
/// on purpose: a word is destructive even inside `sh -c "..."`, so the rule
/// never runs a destructive command without asking; the price is a prompt for
/// a command that only mentions one of these words (`echo rm`).
const destructive_words = [_][]const u8{
    "rm",     "rmdir", "unlink", "shred", "dd",       "mkfs",   "wipefs", "truncate",
    "tee",    "kill",  "killall", "pkill", "shutdown", "reboot", "halt",   "poweroff",
    "chmod",  "chown", "chgrp",   "chattr", "setfacl", "sudoedit",
};

/// The programs whose meaning depends on what follows them.
const destructive_programs = [_][]const u8{ "git", "docker", "podman", "kubectl", "systemctl", "service", "sed", "perl" };

/// A program and the first argument that makes it destructive: `git reset`
/// discards work, `docker rm` deletes a container, `systemctl stop` takes a
/// service down.
const destructive_subcommands = [_][2][]const u8{
    .{ "git", "reset" },     .{ "git", "clean" },  .{ "git", "rm" },       .{ "git", "prune" },
    .{ "git", "checkout" },  .{ "git", "revert" }, .{ "git", "stash" },
    .{ "docker", "rm" },     .{ "docker", "rmi" }, .{ "docker", "prune" }, .{ "docker", "stop" },
    .{ "docker", "kill" },   .{ "docker", "system" },
    .{ "podman", "rm" },     .{ "podman", "rmi" }, .{ "podman", "prune" }, .{ "podman", "stop" },
    .{ "podman", "kill" },
    .{ "kubectl", "delete" }, .{ "kubectl", "drain" }, .{ "kubectl", "scale" },
    .{ "systemctl", "stop" }, .{ "systemctl", "restart" }, .{ "systemctl", "disable" },
    .{ "systemctl", "mask" }, .{ "systemctl", "kill" }, .{ "systemctl", "poweroff" },
    .{ "systemctl", "reboot" },
    .{ "service", "stop" },  .{ "service", "restart" },
};

/// A program, its subcommand and the flag that makes that pair destructive:
/// `git push --force` rewrites a remote branch, `git branch -D` drops commits.
const destructive_flags = [_][3][]const u8{
    .{ "git", "push", "--force" }, .{ "git", "push", "-f" },   .{ "git", "push", "--force-with-lease" },
    .{ "git", "push", "--mirror" }, .{ "git", "push", "--delete" },
    .{ "git", "branch", "-D" },    .{ "git", "branch", "-d" }, .{ "git", "branch", "--delete" },
    .{ "git", "tag", "-d" },       .{ "git", "tag", "--delete" },
    .{ "git", "stash", "drop" },   .{ "git", "stash", "clear" },
};

/// Whether a remote command line is destructive, and so needs the confirmation
/// when `confirm` is true (its captured default).
pub fn isDestructive(remote: []const u8) bool {
    if (hasFileRedirection(remote)) return true;
    var words: Words = .{ .text = remote };
    var program: []const u8 = "";
    var sub: []const u8 = "";
    while (words.next()) |word| {
        for (destructive_words) |verb| if (std.mem.eql(u8, word, verb)) return true;
        // `sed -i`/`perl -i` rewrite their input in place, wherever the flag sits.
        if (isInPlace(program) and isInPlaceFlag(word)) return true;
        if (program.len != 0 and subcommandDestructive(program, word)) return true;
        if (program.len != 0 and flagDestructive(program, sub, word)) return true;
        if (isProgram(word)) {
            program = word;
            sub = "";
            continue;
        }
        // The first non-option word after the program is its subcommand.
        if (program.len != 0 and sub.len == 0 and word.len != 0 and word[0] != '-') sub = word;
    }
    return false;
}

fn subcommandDestructive(program: []const u8, word: []const u8) bool {
    for (destructive_subcommands) |pair| {
        if (std.mem.eql(u8, program, pair[0]) and std.mem.eql(u8, word, pair[1])) return true;
    }
    return false;
}

fn flagDestructive(program: []const u8, sub: []const u8, word: []const u8) bool {
    if (sub.len == 0) return false;
    for (destructive_flags) |triple| {
        if (std.mem.eql(u8, program, triple[0]) and std.mem.eql(u8, sub, triple[1]) and std.mem.eql(u8, word, triple[2])) return true;
    }
    return false;
}

fn isProgram(word: []const u8) bool {
    for (destructive_programs) |program| if (std.mem.eql(u8, word, program)) return true;
    return false;
}

fn isInPlace(program: []const u8) bool {
    return std.mem.eql(u8, program, "sed") or std.mem.eql(u8, program, "perl");
}

/// `-i`, `-i.bak`, `-pi`, `--in-place`, `--in-place=.bak`.
fn isInPlaceFlag(word: []const u8) bool {
    if (word.len < 2 or word[0] != '-') return false;
    if (std.mem.startsWith(u8, word, "--in-place")) return true;
    return std.mem.indexOfScalar(u8, word[1..], 'i') != null and word[1] != '-';
}

/// Whether the command line overwrites a file with `>`/`>>`. A descriptor
/// duplication (`2>&1`) and the null and standard-stream devices are not
/// overwrites; everything else is, because the remote file loses its contents.
fn hasFileRedirection(remote: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, remote, at, '>')) |i| {
        var j = i + 1;
        if (j < remote.len and remote[j] == '>') j += 1;
        if (j < remote.len and remote[j] == '&') {
            at = j + 1;
            continue;
        }
        while (j < remote.len and (remote[j] == ' ' or remote[j] == '\t')) j += 1;
        const start = j;
        while (j < remote.len and !isSeparator(remote[j])) j += 1;
        const target = remote[start..j];
        if (target.len != 0 and !isInnocuousTarget(target)) return true;
        at = @max(j, i + 1);
    }
    return false;
}

fn isInnocuousTarget(target: []const u8) bool {
    return std.mem.eql(u8, target, "/dev/null") or
        std.mem.eql(u8, target, "/dev/stdout") or
        std.mem.eql(u8, target, "/dev/stderr") or
        std.mem.startsWith(u8, target, "/dev/fd/");
}

/// The remote command as words: maximal runs of anything but whitespace and the
/// characters a remote shell acts on. Quotes are separators, so `sh -c 'rm x'`
/// yields `rm`; nothing a shell would treat as one word is split apart.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Words) ?[]const u8 {
        while (self.at < self.text.len and isSeparator(self.text[self.at])) self.at += 1;
        if (self.at == self.text.len) return null;
        const start = self.at;
        while (self.at < self.text.len and !isSeparator(self.text[self.at])) self.at += 1;
        return self.text[start..self.at];
    }
};

fn isSeparator(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\r', '\n', ';', '&', '|', '(', ')', '{', '}', '<', '>', '$', '`', '\'', '"', '\\', '=' => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// The run
// ---------------------------------------------------------------------------

/// The deadline and the caller's abort as one cancellation source.
const Deadline = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },
    inner: ?*tools.CancelSrc = null,
    /// Monotonic milliseconds; 0 means no deadline.
    at_ms: i64 = 0,

    const Bind = tools.CancelSrc.Bind(@This(), isCanceled);

    fn isCanceled(self: *@This()) bool {
        if (self.inner) |inner| if (inner.isCanceled()) return true;
        return self.at_ms != 0 and monotonicMs() >= self.at_ms;
    }

    fn expired(self: *const @This()) bool {
        return self.at_ms != 0 and monotonicMs() >= self.at_ms;
    }
};

fn monotonicMs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, iog.get()).nanoseconds, std.time.ns_per_ms));
}

/// Stops the stream at `stream_cap_bytes`.
const Cap = struct {
    limit: usize,
    fn onData(data: ?*anyopaque, stdout: []const u8) bool {
        const self: *Cap = @ptrCast(@alignCast(data.?));
        return stdout.len > self.limit;
    }
};

/// What Pi's `ctx.ui.confirm` answered for this call, when it was asked.
pub const Confirmation = enum { approved, declined };

fn execute(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const parsed = parseArgs(args) catch return fail(ctx, "invalid ssh_run arguments", .{});
    const remote = try remoteCommand(ctx.alloc, parsed);
    defer ctx.alloc.free(remote);
    // P14: `confirm` (the captured default true) asks before a destructive
    // remote command. The channel is Pi's `ctx.ui.confirm`: the approval
    // overlay in the TUI, and Pi's `noOpUIContext` — `false` — in a run with no
    // UI, which is what `-p` and `--mode json` are.
    var confirmation: ?Confirmation = null;
    if (parsed.confirm and isDestructive(remote)) {
        const effect = try approvalTextAlloc(ctx.alloc, parsed.host, remote);
        defer ctx.alloc.free(effect);
        const answer = try ctx.askConfirm(.{ .title = confirm_title, .message = effect });
        confirmation = if (answer == .yes) .approved else .declined;
        if (confirmation == .declined) return refused(ctx, parsed, remote);
    }
    // The PATH is read as owned bytes: on Windows the borrowed read copies into
    // one kilobyte buffer, and a PATH of several kilobytes reads as unset
    // there - which made the tool answer "ssh not found on PATH" on a machine
    // that has ssh.
    const path_env = try ctx.env.getOwned(ctx.alloc, "PATH");
    defer if (path_env) |value| ctx.alloc.free(value);
    const ssh = (try locateSsh(ctx.alloc, path_env)) orelse
        return fail(ctx, "ssh not found on PATH: no SSH client ({s}) to run `ssh {s}`", .{ exe_name, parsed.host });
    defer ctx.alloc.free(ssh);
    const argv = try buildArgv(ctx.alloc, ssh, parsed.host, remote);
    defer ctx.alloc.free(argv);

    var deadline: Deadline = .{ .inner = ctx.cancel };
    if (parsed.timeout_ms > 0) deadline.at_ms = monotonicMs() + @max(parsed.timeoutValue(), 1);
    var cap: Cap = .{ .limit = stream_cap_bytes };
    const started = monotonicMs();
    const result = ctx.proc.stream(ctx.alloc, argv, .{ .data = &cap, .on_data = Cap.onData, .cancel = &deadline.cancel_src }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutputTooLarge => return fail(ctx, "ssh output exceeded the {d} byte limit", .{stream_cap_bytes}),
        error.SpawnFailed => return fail(ctx, "failed to start {s}: {s}", .{ exe_name, ctx.proc.spawnMessage() }),
    };
    defer result.run.deinit(ctx.alloc);
    const wall_ms = monotonicMs() - started;

    const combined = try std.mem.concat(ctx.alloc, u8, &.{ result.run.stdout, result.run.stderr });
    defer ctx.alloc.free(combined);
    const truncation = pi_exec.truncateTail(combined, max_output_lines, max_output_bytes);

    const text = try renderText(ctx.alloc, .{
        .host = parsed.host,
        .remote = remote,
        .end = result.end,
        .timed_out = deadline.expired(),
        .timeout_value = parsed.timeoutValue(),
        .exit_code = result.run.code,
        .content = truncation.content,
    });
    errdefer ctx.alloc.free(text);
    const details = try renderDetails(ctx.alloc, .{
        .host = parsed.host,
        .remote = remote,
        .cwd = parsed.cwd,
        .args = parsed,
        .exit_code = result.run.code,
        .wall_ms = wall_ms,
        .truncation = truncation,
        .end = result.end,
        .timed_out = deadline.expired(),
        .confirmation = confirmation,
    });
    const is_err = result.end != .finished or (result.run.code orelse 1) != 0;
    return .{ .text = text, .details_json = details, .is_err = is_err };
}

const View = struct {
    host: []const u8,
    remote: []const u8,
    end: pi_proc.StreamEnd,
    timed_out: bool,
    timeout_value: i64,
    exit_code: ?i32,
    content: []const u8,
};

/// The model-visible text: the command's output (tail-truncated like Pi's
/// `bash`), with the reason when the run did not finish normally.
fn renderText(alloc: Allocator, view: View) ![]u8 {
    if (view.end == .canceled and !view.timed_out) return alloc.dupe(u8, "Operation aborted");
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    if (view.end == .canceled) {
        try w.print("ssh_run timed out after {d} ms on `ssh {s}`", .{ view.timeout_value, view.host });
    } else if (view.content.len == 0) {
        try w.writeAll("(no output)");
    } else {
        try w.writeAll(view.content);
    }
    if (view.end == .stopped) {
        if (view.content.len != 0) try w.writeByte('\n');
        try w.print("[output exceeded {d} bytes; the SSH client was stopped]", .{stream_cap_bytes});
    }
    if (view.exit_code) |code| if (code != 0) {
        if (view.end == .finished and view.content.len != 0) try w.writeByte('\n');
        try w.print("[exit code {d}]", .{code});
    };
    return out.toOwnedSlice();
}

const Details = struct {
    host: []const u8,
    remote: []const u8,
    cwd: ?[]const u8,
    args: Args,
    exit_code: ?i32,
    wall_ms: i64,
    truncation: pi_exec.Truncation,
    end: pi_proc.StreamEnd,
    timed_out: bool,
    /// Null when the confirmation was not asked (safe command, or `confirm`
    /// false): `"confirmed":null` says nothing was asked, not that it passed.
    confirmation: ?Confirmation = null,
};

/// `details` of the result: what ran where, how it ended, and Pi's own
/// truncation object (`pi_exec.Truncation.writeJson`).
fn renderDetails(alloc: Allocator, d: Details) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"host\":");
    try pi_args.writeJsonString(w, d.host);
    try w.writeAll(",\"command\":");
    try pi_args.writeJsonString(w, d.remote);
    try w.writeAll(",\"cwd\":");
    if (d.cwd) |cwd| try pi_args.writeJsonString(w, cwd) else try w.writeAll("null");
    try w.print(",\"timeoutMs\":{d},\"confirm\":{s},\"confirmed\":", .{
        d.args.timeoutValue(),
        if (d.args.confirm) "true" else "false",
    });
    if (d.confirmation) |c| try w.writeAll(if (c == .approved) "true" else "false") else try w.writeAll("null");
    try w.writeAll(",\"exitCode\":");
    if (d.exit_code) |code| try w.print("{d}", .{code}) else try w.writeAll("null");
    try w.print(",\"wallTimeMs\":{d},\"timedOut\":{s},\"canceled\":{s},\"outputTruncated\":{s},\"truncation\":", .{
        d.wall_ms,
        if (d.timed_out) "true" else "false",
        if (d.end == .canceled) "true" else "false",
        if (d.truncation.truncated) "true" else "false",
    });
    try d.truncation.writeJson(w);
    try w.writeAll("}");
    return out.toOwnedSlice();
}

fn fail(ctx: *const plugin.Ctx, comptime fmt: []const u8, fmt_args: anytype) !plugin.Outcome {
    return .{ .text = try std.fmt.allocPrint(ctx.alloc, fmt, fmt_args), .is_err = true };
}

/// The tool's answer when the confirmation was declined: the refusal text, and
/// details that say nothing ran (`"confirmed":false`, `"exitCode":null`).
fn refused(ctx: *const plugin.Ctx, parsed: Args, remote: []const u8) !plugin.Outcome {
    const text = try refusalAlloc(ctx.alloc, parsed.host, remote);
    errdefer ctx.alloc.free(text);
    const details = try renderDetails(ctx.alloc, .{
        .host = parsed.host,
        .remote = remote,
        .cwd = parsed.cwd,
        .args = parsed,
        .exit_code = null,
        .wall_ms = 0,
        .truncation = pi_exec.truncateTail("", max_output_lines, max_output_bytes),
        .end = .finished,
        .timed_out = false,
        .confirmation = .declined,
    });
    return .{ .text = text, .details_json = details, .is_err = true };
}

// ---------------------------------------------------------------------------
// Tests: local only, a fake `ssh` on a test PATH. No real connection.
// ---------------------------------------------------------------------------

const testing = std.testing;

const FakeEnv = struct {
    path_value: ?[]const u8 = null,

    fn env(self: *const FakeEnv) plugin.Env {
        return .{ .context = self, .get_fn = get };
    }

    fn get(context: ?*const anyopaque, key: []const u8) ?[]const u8 {
        const self: *const FakeEnv = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, key, "PATH")) return self.path_value;
        return null;
    }
};

/// A temporary directory holding the fake client, first and only on the PATH:
/// no entry of the real PATH is visible, so the real SSH client cannot be
/// reached from a test.
///
/// The fake is a stand-in remote shell, because that is what `ssh` is asked to
/// start: on POSIX it is a `#!/bin/sh` script that runs the command line it
/// received, and on Windows, where a script cannot be started without a shell,
/// it is a copy of the system command processor under the name `ssh.exe`,
/// driven by `host = "/c"` (which is how that program takes a command line).
const Fixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    path_value: []u8,

    const script_posix =
        \\#!/bin/sh
        \\# A stand-in remote host: the second argument is the command line ssh sends.
        \\exec /bin/sh -c "$2"
        \\
    ;

    fn init(alloc: Allocator, with_client: bool) !Fixture {
        var fixture: Fixture = .{ .alloc = alloc, .tmp = std.testing.tmpDir(.{}), .root = &.{}, .path_value = &.{} };
        errdefer fixture.tmp.cleanup();
        fixture.root = try iog.realpathAlloc(alloc, fixture.tmp.dir, ".");
        errdefer alloc.free(fixture.root);
        if (with_client) try fixture.writeClient();
        fixture.path_value = try alloc.dupe(u8, fixture.root);
        return fixture;
    }

    fn writeClient(self: *Fixture) !void {
        if (is_windows) {
            var vars = try iog.environMap(self.alloc);
            defer vars.deinit();
            const system_root = blk: {
                var it = vars.iterator();
                while (it.next()) |entry| {
                    if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "SystemRoot")) break :blk entry.value_ptr.*;
                }
                break :blk "C:\\Windows";
            };
            const source = try std.fmt.allocPrint(self.alloc, "{s}\\System32\\cmd.exe", .{system_root});
            defer self.alloc.free(source);
            const file = try iog.openFileAbsolute(source, .{});
            defer iog.close(file);
            const bytes = try iog.readFileAllocHandle(self.alloc, file, 8 * 1024 * 1024);
            defer self.alloc.free(bytes);
            try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = exe_name, .data = bytes });
            return;
        }
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = exe_name, .data = script_posix });
        // 0.17: `File.chmod` is `Io.File.setPermissions` with a mode enum.
        var script = try self.tmp.dir.openFile(iog.get(), exe_name, .{ .mode = .read_write });
        defer script.close(iog.get());
        try script.setPermissions(iog.get(), @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(0o755)))));
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.path_value);
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }

    /// The host argument that drives the fake client on this platform.
    fn host(self: *const Fixture) []const u8 {
        _ = self;
        return if (is_windows) "/c" else "lab-box";
    }

    /// A command line the fake remote shell runs on this platform.
    fn cmd(self: *const Fixture, posix: []const u8, windows: []const u8) []const u8 {
        _ = self;
        return if (is_windows) windows else posix;
    }

    /// A command line that keeps running without starting another program: the
    /// client is killed by the tool, so nothing may hold its pipes open behind
    /// it (a real `ssh` has no local child either).
    fn cmdHang(self: *const Fixture) []const u8 {
        _ = self;
        return if (is_windows)
            "for /L %i in (1,1,2147483647) do @ver >nul"
        else
            // No quotes: the tests splice this into JSON arguments unescaped. A builtin
            // loop, so it runs in the shell process the abort kills.
            "while :; do :; done";
    }
};

/// The `plugin.Ctx` a test hands the handler: the fake PATH and, when it is
/// set, the caller's abort and the confirmation channel.
const Harness = struct {
    alloc: Allocator,
    env: FakeEnv,
    capture: ?*Capture = null,
    cancel: ?*tools.CancelSrc = null,
    /// Null is Pi's `noOpUIContext`: a run with no UI (`-p`, `--mode json`).
    confirm: ?*FakeConfirm = null,

    fn ctx(self: *Harness) plugin.Ctx {
        return .{
            .alloc = self.alloc,
            .http = null,
            .env = self.env.env(),
            .cancel = self.cancel,
            .proc = if (self.capture) |c| c.proc() else pi_proc.std_runner,
            .confirm = if (self.confirm) |c| &c.confirm else null,
        };
    }
};

/// Pi's `ctx.ui.confirm(title, message)` as the tests see it: it counts the
/// questions, keeps the last one, and answers with the scripted answer.
const FakeConfirm = struct {
    confirm: plugin.Confirm = .{ .vt = &plugin.Confirm.Bind(@This(), @This().ask).vt },
    answer: plugin.Confirm.Answer = .yes,
    asks: usize = 0,
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,
    message_buf: [4096]u8 = undefined,
    message_len: usize = 0,

    fn ask(self: *@This(), req: plugin.Confirm.Request) !plugin.Confirm.Answer {
        self.asks += 1;
        self.title_len = @min(req.title.len, self.title_buf.len);
        @memcpy(self.title_buf[0..self.title_len], req.title[0..self.title_len]);
        self.message_len = @min(req.message.len, self.message_buf.len);
        @memcpy(self.message_buf[0..self.message_len], req.message[0..self.message_len]);
        return self.answer;
    }

    fn askedTitle(self: *const @This()) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    fn askedMessage(self: *const @This()) []const u8 {
        return self.message_buf[0..self.message_len];
    }
};

/// Records the argv the handler asks for and answers with canned output, so a
/// test can check argument passing without starting a program. The elements are
/// copied: the handler frees its own buffers when it returns.
const Capture = struct {
    argv: [8][]const u8 = undefined,
    argc: usize = 0,
    buf: [2048]u8 = undefined,
    len: usize = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    code: i32 = 0,

    fn proc(self: *Capture) pi_proc.Runner {
        return .{ .ctx = self, .run_fn = runFn };
    }

    fn runFn(context: ?*anyopaque, alloc: Allocator, argv: []const []const u8) pi_proc.RunError!pi_proc.RunResult {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        self.argc = 0;
        self.len = 0;
        for (argv) |item| {
            if (self.argc == self.argv.len or item.len > self.buf.len - self.len) break;
            const start = self.len;
            @memcpy(self.buf[start..][0..item.len], item);
            self.len += item.len;
            self.argv[self.argc] = self.buf[start..self.len];
            self.argc += 1;
        }
        return .{
            .stdout = alloc.dupe(u8, self.stdout) catch return error.OutOfMemory,
            .stderr = alloc.dupe(u8, self.stderr) catch return error.OutOfMemory,
            .code = self.code,
        };
    }
};

fn runArgs(ctx_alloc: Allocator, raw: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, ctx_alloc, raw, .{ .allocate = .alloc_always, .parse_numbers = false });
}

test "P14-SSH the tool name, schema and description are the captured inventory's" {
    try testing.expectEqualStrings("ssh_run", spec.name);
    try testing.expectEqualStrings("ssh_run", name);
    try testing.expectEqualStrings("ssh_run.ts", extension_file);
    try testing.expectEqualStrings(spec.schema_json, schema_json);
    // The inventory's `plugin:ssh_run.ts:SshRunParams` bytes, property by property.
    const inventory =
        \\{"type":"object","required":["host","command"],"properties":{"host":{"type":"string","description":"SSH Host alias from ~/.ssh/config"},"command":{"type":"string","description":"Shell command to execute on the remote host"},"cwd":{"type":"string","description":"Remote working directory; prepends `cd <cwd> && `"},"timeout_ms":{"type":"number","description":"Timeout in milliseconds (default 60000, max 600000)","default":60000},"confirm":{"type":"boolean","description":"If true (default), prompt before running destructive commands","default":true}}}
    ;
    try testing.expectEqualStrings(inventory, spec.schema_json);
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, spec.schema_json, .{});
    defer parsed.deinit();
    const props = parsed.value.object.get("properties").?.object;
    try testing.expectEqual(@as(usize, 5), props.count());
    try testing.expectEqualStrings("SSH Host alias from ~/.ssh/config", props.get("host").?.object.get("description").?.string);
    try testing.expectEqualStrings("Shell command to execute on the remote host", props.get("command").?.object.get("description").?.string);
    try testing.expectEqualStrings("Remote working directory; prepends `cd <cwd> && `", props.get("cwd").?.object.get("description").?.string);
    try testing.expectEqualStrings("Timeout in milliseconds (default 60000, max 600000)", props.get("timeout_ms").?.object.get("description").?.string);
    try testing.expectEqualStrings("If true (default), prompt before running destructive commands", props.get("confirm").?.object.get("description").?.string);
    try testing.expectEqual(@as(usize, 2), parsed.value.object.get("required").?.array.items.len);
    try testing.expectEqual(@as(i64, 60000), props.get("timeout_ms").?.object.get("default").?.integer);
    try testing.expect(props.get("confirm").?.object.get("default").?.bool);
    // The description says what the captured fields say, and nothing else.
    try testing.expectEqualStrings(description, spec.description);
    for ([_][]const u8{ "host", "command", "cwd", "timeout_ms", "confirm", "60000", "600000" }) |word| {
        try testing.expect(std.mem.indexOf(u8, spec.description, word) != null);
    }
    // Pi deactivates extension tools in Plan mode; the tool opens a connection.
    try testing.expect(!spec.plan);
    try testing.expect(spec.network);
    try testing.expect(spec.ext == .unpinned);
    try testing.expectEqualStrings("ssh_run.ts", spec.ext.unpinned.name);
}

test "P14-SSH the host and the command are argv elements, never a local shell" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    var capture: Capture = .{ .stdout = "remote-said\n" };
    // The command deletes something, so `confirm` (default true) asks first;
    // this test approves, and the next line checks the question carries the
    // same bytes the client is given.
    var confirm: FakeConfirm = .{ .answer = .yes };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .capture = &capture, .confirm = &confirm };
    var ctx = harness.ctx();
    // A host alias with a space and a command with quotes, spaces and shell
    // metacharacters: each stays one element, unquoted and unjoined.
    const raw =
        \\{"host":"lab box","command":"printf '%s\\n' \"a b\"; rm -rf /tmp/x && echo done"}
    ;
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(!outcome.is_err);
    try testing.expectEqualStrings("remote-said\n", outcome.text);
    try testing.expectEqual(@as(usize, 3), capture.argc);
    // argv[0] is the client the PATH names, then the host, then the command.
    try testing.expectEqualStrings(fixture.path_value, std.fs.path.dirname(capture.argv[0]).?);
    try testing.expect(std.mem.endsWith(u8, capture.argv[0], exe_name));
    try testing.expectEqualStrings("lab box", capture.argv[1]);
    try testing.expectEqualStrings("printf '%s\\n' \"a b\"; rm -rf /tmp/x && echo done", capture.argv[2]);
    // The approval asked once, and its text holds exactly that element.
    try testing.expectEqual(@as(usize, 1), confirm.asks);
    try testing.expect(std.mem.indexOf(u8, confirm.askedMessage(), capture.argv[2]) != null);
    // No element carries a shell invocation.
    for (capture.argv[0..capture.argc]) |item| {
        try testing.expect(std.mem.indexOf(u8, item, "-c ") == null);
    }
}

test "P14-SSH a remote cwd is prepended as a quoted cd, and timeout_ms is bounded" {
    const alloc = testing.allocator;
    const cases = [_]struct { cwd: []const u8, want: []const u8 }{
        .{ .cwd = "work", .want = "cd work && ls" },
        .{ .cwd = "/var/log", .want = "cd /var/log && ls" },
        .{ .cwd = "/home/me/my dir", .want = "cd '/home/me/my dir' && ls" },
        .{ .cwd = "/it's", .want = "cd '/it'\\''s' && ls" },
    };
    for (cases) |case| {
        const parsed: Args = .{ .host = "h", .command = "ls", .cwd = case.cwd };
        const remote = try remoteCommand(alloc, parsed);
        defer alloc.free(remote);
        try testing.expectEqualStrings(case.want, remote);
    }
    const plain: Args = .{ .host = "h", .command = "ls" };
    const remote = try remoteCommand(alloc, plain);
    defer alloc.free(remote);
    try testing.expectEqualStrings("ls", remote);

    const timeouts = [_]struct { raw: []const u8, want: f64 }{
        .{ .raw = "{}", .want = default_timeout_ms },
        .{ .raw = "{\"timeout_ms\":1500}", .want = 1500 },
        .{ .raw = "{\"timeout_ms\":999999}", .want = max_timeout_ms },
        .{ .raw = "{\"timeout_ms\":0}", .want = 0 },
    };
    for (timeouts) |case| {
        var full: std.ArrayList(u8) = .empty;
        defer full.deinit(alloc);
        try full.appendSlice(alloc, "{\"host\":\"h\",\"command\":\"c\"");
        if (!std.mem.eql(u8, case.raw, "{}")) {
            try full.appendSlice(alloc, ",");
            try full.appendSlice(alloc, case.raw[1 .. case.raw.len - 1]);
        }
        try full.append(alloc, '}');
        var parsed = try runArgs(alloc, full.items);
        defer parsed.deinit();
        const values = try parseArgs(parsed.value);
        try testing.expectEqual(case.want, values.timeout_ms);
        try testing.expect(values.confirm);
    }
    var off = try runArgs(alloc, "{\"host\":\"h\",\"command\":\"c\",\"confirm\":false}");
    defer off.deinit();
    try testing.expect(!(try parseArgs(off.value)).confirm);
    try testing.expectError(error.InvalidArgs, parseArgs(.{ .string = "not an object" }));
}

test "P14-SSH a missing client on PATH is a tool error, not a crash" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, false);
    defer fixture.deinit();
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value } };
    var ctx = harness.ctx();
    var args = try runArgs(alloc, "{\"host\":\"h\",\"command\":\"ls\"}");
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "ssh not found on PATH") != null);
    // No PATH at all is the same answer, not a crash.
    var none: FakeEnv = .{};
    var empty = plugin.Ctx{ .alloc = alloc, .env = none.env() };
    const missing = try execute(&empty, args.value);
    defer missing.deinit(alloc);
    try testing.expect(missing.is_err);
}

test "P14-SSH the fake client on PATH runs, and its output is the tool's text" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value } };
    var ctx = harness.ctx();
    const raw = try std.fmt.allocPrint(alloc, "{{\"host\":\"{s}\",\"command\":\"echo remote-said\"}}", .{fixture.host()});
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    // The fake client ran and its stdout is what the model sees.
    try testing.expect(!outcome.is_err);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "remote-said") != null);
    const details = outcome.details_json.?;
    try testing.expect(std.mem.indexOf(u8, details, "\"cwd\":null") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"exitCode\":0") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"outputTruncated\":false") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"confirm\":true") != null);
}

test "ENV-WIN: the ssh client is found on a PATH longer than the borrowed buffer" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    // A Windows PATH is routinely several kilobytes, longer than the kilobyte a
    // borrowed read copies into, which reads such a value as unset. The padding
    // entries do not exist, so the client is found only if the whole PATH was
    // handed over.
    const separator: u8 = if (builtin.os.tag == .windows) ';' else ':';
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(alloc);
    while (list.items.len < 1500) {
        try list.appendSlice(alloc, "/pz-env-win-pad");
        try list.append(alloc, separator);
    }
    try list.appendSlice(alloc, fixture.path_value);
    const long_path = list.items;
    try testing.expect(long_path.len > plugin.WindowsEnv.borrowed_buffer_len);
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PATH", .value = long_path }} };
    try testing.expect(env.env().get("PATH") == null);

    var capture: Capture = .{};
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .proc = capture.proc() };
    const raw = try std.fmt.allocPrint(alloc, "{{\"host\":\"{s}\",\"command\":\"echo remote-said\"}}", .{fixture.host()});
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    if (outcome.is_err) std.debug.print("ENV-WIN ssh outcome: {s}\n", .{outcome.text});
    try testing.expect(!outcome.is_err);
    const client = try std.fs.path.join(alloc, &.{ fixture.path_value, exe_name });
    defer alloc.free(client);
    try testing.expect(capture.argc > 0);
    try testing.expectEqualStrings(client, capture.argv[0]);
}

test "P14-SSH a non-zero exit is an error result that still shows the output" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value } };
    var ctx = harness.ctx();
    const raw = try std.fmt.allocPrint(alloc, "{{\"host\":\"{s}\",\"command\":\"{s}\"}}", .{
        fixture.host(),
        fixture.cmd("echo remote-failed; exit 3", "echo remote-failed & exit /b 3"),
    });
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "remote-failed") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "[exit code 3]") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.details_json.?, "\"exitCode\":3") != null);
}

test "P14-SSH output is truncated to the last 2000 lines, like Pi's bash" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value } };
    var ctx = harness.ctx();
    const raw = try std.fmt.allocPrint(alloc, "{{\"host\":\"{s}\",\"command\":\"{s}\"}}", .{
        fixture.host(),
        fixture.cmd(
            "i=1; while [ $i -le 2500 ]; do echo line $i; i=$((i+1)); done",
            "for /L %i in (1,1,2500) do @echo line %i",
        ),
    });
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(!outcome.is_err);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, outcome.text, '\n');
    while (it.next()) |_| lines += 1;
    // 2500 lines are under the 50KB bound, so the line bound is what cuts: the
    // tail keeps exactly the last 2000 lines and their final newline is gone.
    try testing.expectEqual(max_output_lines, lines);
    try testing.expect(std.mem.startsWith(u8, outcome.text, fixture.cmd("line 501\n", "line 501\r\n")));
    try testing.expect(std.mem.endsWith(u8, outcome.text, fixture.cmd("line 2500", "line 2500\r")));
    const details = outcome.details_json.?;
    try testing.expect(std.mem.indexOf(u8, details, "\"outputTruncated\":true") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"truncatedBy\":\"lines\"") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"totalLines\":2500") != null);
}

test "P14-SSH timeout_ms kills the client and reports the deadline" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    // The hang fixture is destructive on Windows: its command redirects the
    // loop's output (`>nul`), which the destructive rule reads as an
    // overwrite, so `confirm` (the captured default true) asks before the
    // command runs. The question is answered "yes" here - the test is about
    // the deadline that follows, not about the question.
    var confirm: FakeConfirm = .{ .answer = .yes };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .confirm = &confirm };
    var ctx = harness.ctx();
    const raw = try std.fmt.allocPrint(alloc, "{{\"host\":\"{s}\",\"command\":\"{s}\",\"timeout_ms\":400}}", .{
        fixture.host(),
        fixture.cmdHang(),
    });
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const started = monotonicMs();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    const elapsed = monotonicMs() - started;
    try testing.expect(outcome.is_err);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "timed out after 400 ms") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.details_json.?, "\"timedOut\":true") != null);
    // The destructive fixture triggers the confirmation on Windows (its
    // command redirects the loop's output, `>nul`), and the question is asked
    // once and approved. The POSIX fixture is not destructive, so nothing is
    // asked there.
    if (is_windows) try testing.expectEqual(@as(usize, 1), confirm.asks);
    // The fake command never ends by itself; the deadline does.
    try testing.expect(elapsed < 15000);
}

test "P14-SSH an abort kills the client and the call is aborted" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    var abort: AbortAfter = .{ .after_ms = 300 };
    // The hang fixture is destructive on Windows (its command redirects the
    // loop's output, `>nul`), so `confirm` asks before it runs. The question is
    // answered "yes" here: the test is about the abort that follows.
    var confirm: FakeConfirm = .{ .answer = .yes };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .cancel = &abort.cancel_src, .confirm = &confirm };
    var ctx = harness.ctx();
    const raw = try std.fmt.allocPrint(alloc, "{{\"host\":\"{s}\",\"command\":\"{s}\",\"timeout_ms\":0}}", .{
        fixture.host(),
        fixture.cmdHang(),
    });
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const started = monotonicMs();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    const elapsed = monotonicMs() - started;
    try testing.expect(outcome.is_err);
    try testing.expectEqualStrings("Operation aborted", outcome.text);
    try testing.expect(std.mem.indexOf(u8, outcome.details_json.?, "\"canceled\":true") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.details_json.?, "\"timedOut\":false") != null);
    // The destructive fixture triggers the confirmation on Windows (its
    // command redirects the loop's output, `>nul`), and the question is asked
    // once and approved. The POSIX fixture is not destructive, so nothing is
    // asked there.
    if (is_windows) try testing.expectEqual(@as(usize, 1), confirm.asks);
    try testing.expect(elapsed < 15000);
}

/// An abort that fires once, `after_ms` after the run starts: the same thing Esc
/// does, without a UI.
const AbortAfter = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },
    after_ms: i64 = 0,
    at_ms: i64 = 0,

    const Bind = tools.CancelSrc.Bind(@This(), isCanceled);

    fn isCanceled(self: *@This()) bool {
        const now = monotonicMs();
        if (self.at_ms == 0) self.at_ms = now + self.after_ms;
        return now >= self.at_ms;
    }
};

test "P14-SSH the approval text names the host and the command, like bash names its command" {
    const alloc = testing.allocator;
    const text = try approvalTextAlloc(alloc, "build-host-01", "uname -a");
    defer alloc.free(text);
    try testing.expectEqualStrings("ssh build-host-01 `uname -a`", text);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("ssh build-host-01 `uname -a`", effectText(&buf, "build-host-01", "uname -a"));
    // A long command is cut at a character boundary rather than overflowing.
    var small: [16]u8 = undefined;
    const cut = effectText(&small, "host", "\u{1F600}\u{1F600}\u{1F600}");
    try testing.expect(cut.len <= small.len);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
    // The same text from the call's validated arguments.
    const effect = (try effectAlloc(alloc, "{\"host\":\"build-host-01\",\"command\":\"uname -a\",\"cwd\":\"/srv\"}")).?;
    defer effect.deinit();
    try testing.expectEqualStrings("build-host-01", effect.host);
    try testing.expectEqualStrings("cd /srv && uname -a", effect.remote);
    try testing.expectEqualStrings("ssh build-host-01 `cd /srv && uname -a`", effect.text);
    // Another tool's arguments keep pz's tool-name text.
    try testing.expect((try effectAlloc(alloc, "{\"url\":\"http://a/\"}")) == null);
    try testing.expect((try effectAlloc(alloc, "")) == null);
}

// ---------------------------------------------------------------------------
// P14-CONFIRM: the extension's `confirm`, its destructive rule, and the refusal
// ---------------------------------------------------------------------------

/// A remote command that deletes something harmless, per platform, and prints
/// one line first: the fake client runs it, so nothing here may be able to
/// destroy real data.
fn destructiveCommand(alloc: Allocator, fixture: *const Fixture) ![]u8 {
    const posix = try std.fmt.allocPrint(alloc, "echo remote-removed; rm -f {s}/p14-gone", .{fixture.root});
    defer alloc.free(posix);
    return alloc.dupe(u8, fixture.cmd(posix, "echo remote-removed & rmdir /s /q pz-p14-confirm-none & exit /b 0"));
}

/// The JSON arguments of one call.
fn callArgs(alloc: Allocator, fixture: *const Fixture, command: []const u8, extra: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{{\"host\":\"{s}\",\"command\":\"{s}\"{s}}}", .{ fixture.host(), command, extra });
}

test "P14-CONFIRM a destructive command asks once and runs only after yes" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    const command = try destructiveCommand(alloc, &fixture);
    defer alloc.free(command);
    var confirm: FakeConfirm = .{ .answer = .yes };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .confirm = &confirm };
    var ctx = harness.ctx();
    const raw = try callArgs(alloc, &fixture, command, "");
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    // One question, and it names the host and the exact remote command: the
    // remote effect, not a bare tool name.
    try testing.expectEqual(@as(usize, 1), confirm.asks);
    try testing.expectEqualStrings(confirm_title, confirm.askedTitle());
    const effect = try approvalTextAlloc(alloc, fixture.host(), command);
    defer alloc.free(effect);
    try testing.expectEqualStrings(effect, confirm.askedMessage());
    // Only after the "yes" did the client run; its output is the tool's text.
    try testing.expect(!outcome.is_err);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "remote-removed") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.details_json.?, "\"confirmed\":true") != null);
}

test "P14-CONFIRM a no answers the refusal text and runs nothing" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    const command = try destructiveCommand(alloc, &fixture);
    defer alloc.free(command);
    var confirm: FakeConfirm = .{ .answer = .no };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .confirm = &confirm };
    var ctx = harness.ctx();
    const raw = try callArgs(alloc, &fixture, command, "");
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), confirm.asks);
    const refusal = try refusalAlloc(alloc, fixture.host(), command);
    defer alloc.free(refusal);
    try testing.expect(outcome.is_err);
    try testing.expectEqualStrings(refusal, outcome.text);
    const details = outcome.details_json.?;
    try testing.expect(std.mem.indexOf(u8, details, "\"confirmed\":false") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"exitCode\":null") != null);
    // The same call through a runner that records every start: it is never
    // started, so the refusal is not merely a missing output line.
    var capture: Capture = .{ .stdout = "should not run" };
    var recorded: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .confirm = &confirm, .capture = &capture };
    var recorded_ctx = recorded.ctx();
    const again = try execute(&recorded_ctx, args.value);
    defer again.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), capture.argc);
}

test "P14-CONFIRM a safe command never asks" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    // The scripted answer is "no": if the tool consulted it, nothing would run.
    var confirm: FakeConfirm = .{ .answer = .no };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .confirm = &confirm };
    var ctx = harness.ctx();
    const command = try std.fmt.allocPrint(alloc, "echo remote-said; uname -a", .{});
    defer alloc.free(command);
    const raw = try callArgs(alloc, &fixture, command, "");
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), confirm.asks);
    try testing.expect(!outcome.is_err);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "remote-said") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.details_json.?, "\"confirmed\":null") != null);
}

test "P14-CONFIRM confirm false never asks, even for a destructive command" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    const command = try destructiveCommand(alloc, &fixture);
    defer alloc.free(command);
    var confirm: FakeConfirm = .{ .answer = .no };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .confirm = &confirm };
    var ctx = harness.ctx();
    const raw = try callArgs(alloc, &fixture, command, ",\"confirm\":false");
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), confirm.asks);
    try testing.expect(!outcome.is_err);
    try testing.expect(std.mem.indexOf(u8, outcome.text, "remote-removed") != null);
    const details = outcome.details_json.?;
    try testing.expect(std.mem.indexOf(u8, details, "\"confirm\":false") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"confirmed\":null") != null);
}

test "P14-CONFIRM a run without a UI answers Pi's noOpUIContext: no, and nothing runs" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc, true);
    defer fixture.deinit();
    // No confirmation source at all: `runPrint` never wires one, so this is a
    // `-p` or `--mode json` run, where Pi's `hasUI` is false and its
    // `noOpUIContext.confirm` (`core/extensions/runner.js:132-134`) resolves to
    // `false`. The tool must answer exactly what a "no" answers.
    var capture: Capture = .{ .stdout = "should not run" };
    var harness: Harness = .{ .alloc = alloc, .env = .{ .path_value = fixture.path_value }, .capture = &capture };
    var ctx = harness.ctx();
    const command = try destructiveCommand(alloc, &fixture);
    defer alloc.free(command);
    const raw = try callArgs(alloc, &fixture, command, "");
    defer alloc.free(raw);
    var args = try runArgs(alloc, raw);
    defer args.deinit();
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    const refusal = try refusalAlloc(alloc, fixture.host(), command);
    defer alloc.free(refusal);
    try testing.expectEqualStrings(refusal, outcome.text);
    try testing.expectEqual(@as(usize, 0), capture.argc);
    try testing.expect(std.mem.indexOf(u8, outcome.details_json.?, "\"confirmed\":false") != null);
    // A safe command in the same run needs no UI and does run.
    const safe_raw = try callArgs(alloc, &fixture, "uname -a", "");
    defer alloc.free(safe_raw);
    var safe_args = try runArgs(alloc, safe_raw);
    defer safe_args.deinit();
    const safe = try execute(&ctx, safe_args.value);
    defer safe.deinit(alloc);
    try testing.expect(!safe.is_err);
    try testing.expectEqual(@as(usize, 3), capture.argc);
    try testing.expect(std.mem.indexOf(u8, safe.details_json.?, "\"confirmed\":null") != null);
}

test "P14-CONFIRM the destructive rule asks for deleting, overwriting and stopping, not for inspection" {
    // pz's rule (the extension's list was never captured): a word that deletes,
    // overwrites, kills or stops asks, wherever it sits on the line; a
    // read-only inspection does not.
    const destructive = [_][]const u8{
        "rm -r /srv/app",
        "sudo rm /etc/hosts",
        "ls && rm x",
        "sh -c \"rm -r /srv\"",
        "git reset --hard",
        "git clean -fdx",
        "git push --force origin main",
        "git branch -D old",
        "docker rm -f web",
        "kubectl delete pod web",
        "systemctl stop nginx",
        "service postgresql restart",
        "chmod 600 /etc/shadow",
        "sed -i s/a/b/ /etc/hosts",
        "perl -pi -e s/a/b/ f",
        "truncate -s 0 /var/log/syslog",
        "echo x > /etc/motd",
        "echo x >> /etc/motd",
        "dd if=/dev/zero of=/dev/sda",
        "kill -9 1",
        "shutdown -h now",
    };
    for (destructive) |command| {
        if (isDestructive(command)) continue;
        std.debug.print("P14-CONFIRM: expected destructive: {s}\n", .{command});
        return error.TestExpectedDestructive;
    }
    const safe = [_][]const u8{
        "uname -a",
        "ls -la /srv",
        "df -h",
        "git status",
        "git log --oneline -5",
        "docker ps",
        "systemctl status nginx",
        "cat /etc/hostname",
        "tail -n 20 /var/log/syslog",
        "grep -r needle /srv | head",
        "echo remote-said",
        "cd /srv && ls",
        "make -j4 2>&1",
        "echo hi >/dev/null",
    };
    for (safe) |command| {
        if (!isDestructive(command)) continue;
        std.debug.print("P14-CONFIRM: expected safe: {s}\n", .{command});
        return error.TestExpectedSafe;
    }
}
