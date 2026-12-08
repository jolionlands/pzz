//! The owner's `pi-simplify` 0.2.3 package (row P25), native.
//!
//! Pi loads the package's extension (`package.json`: `pi.extensions =
//! ["dist/index.js"]`), which registers one slash command:
//!
//!   * `simplify`, described as "Review recently changed code for clarity,
//!     consistency, and maintainability improvements"
//!     (`src/index.ts:8-13`), with the handler of `src/simplify-command.ts`.
//!
//! The handler does three things (`src/simplify-command.ts:30-48`):
//!
//!   1. it parses the arguments (`parseArgs`, `:11-28`): `--staged`,
//!      `--ref=<ref>` (default `HEAD`), and bare file paths;
//!   2. it collects the changed files and their changed line ranges with
//!      `git diff` (`src/git-diff.ts:89-120`); with no changed file it
//!      notifies "No changed files found. Specify file paths or make some
//!      changes first." at `info` level and stops (`:38-44`);
//!   3. it builds the review prompt (`src/prompt-builder.ts:18-47`) and sends
//!      it as a user message with `{ deliverAs: "followUp" }` (`:46-47`).
//!
//! pz cannot run a TypeScript extension, so the command is native here. The
//! package ships no prompt or skill file (`git ls-tree` of the package: `dist`,
//! `src`, `README.md`, `package.json`; `pi.extensions` names one JavaScript
//! file), so there is no resource to read from the profile's package
//! directory: every text below is the package's own, built in code, and the
//! `file:line` citations name `.pi-ref/packages/pi-simplify@0.2.3`.
//!
//! Every string is byte for byte the package's:
//!
//!   * `command_name` and `description`: `src/index.ts:8-13`;
//!   * `no_files_text`: `src/simplify-command.ts:39-42`;
//!   * `prompt_head` / `prompt_tail`: `src/prompt-builder.ts:21-47`;
//!   * `fileLine`: the four shapes of `formatFile`, `src/prompt-builder.ts:3-16`.
//!
//! ## What pz reports where the package reports nothing
//!
//! `pi.exec` throws when the child cannot be started at all; the package does
//! not catch it, so Pi prints its extension-error line. pz cannot run the
//! extension, so it maps an unavailable `git` to the result the package gives
//! for a `git` that exits non-zero — no changed file, and the package's own
//! `info` notice. A `git` command that exits non-zero keeps the package's own
//! handling: the file list falls back to `HEAD~1`, and a per-file diff that
//! fails leaves that file's `changedLines` undefined, which the prompt spells
//! "changed lines unavailable — inspect git diff before editing"
//! (`src/git-diff.ts:82-85`, `src/prompt-builder.ts:5-7`).
const std = @import("std");
const iog = @import("iog");

const Allocator = std.mem.Allocator;

/// `COMMAND_NAME` (`src/simplify-command.ts:9`).
pub const command_name = "simplify";

/// The registered command's description (`src/index.ts:9-10`). Pi shows it in
/// its slash menu, so it is the package's text, not pz's.
pub const description = "Review recently changed code for clarity, consistency, and maintainability improvements";

/// The installed package's name (`package.json`), and the row's package.
pub const package_name = "pi-simplify";

/// The `ctx.ui.notify` text for a run with nothing to review
/// (`src/simplify-command.ts:39-42`).
pub const no_files_text = "No changed files found. Specify file paths or make some changes first.";

/// `ref` of `parseArgs` (`src/simplify-command.ts:14`).
pub const default_ref = "HEAD";

/// The ref the fallback diff uses (`src/git-diff.ts:113`).
const fallback_ref = "HEAD~1";

/// The most any `git` answer may hold. The package reads `name-status` and
/// `--unified=0` diffs, which are small; this only stops a runaway child.
pub const max_output = 8 * 1024 * 1024;

// ---------------------------------------------------------------------------
// Publication: which runs have the command at all.
// ---------------------------------------------------------------------------

/// A Pi-profile run whose profile installs `pi-simplify` publishes `/simplify`,
/// exactly when Pi would have loaded the extension that registers it. Every
/// other run has no such command: the line is a prompt template (or a prompt)
/// there, as it is in Pi without the package.
///
/// Set once per run at startup (`app/runtime.zig`), the way the worktree
/// commands' availability is: a Pi-profile run must not leak its answer into
/// the next run of the same process.
var enabled_state: bool = false;

pub fn setEnabled(on: bool) void {
    enabled_state = on;
}

pub fn enabled() bool {
    return enabled_state;
}

/// True when `name` is the command the package registers.
pub fn isCommand(name: []const u8) bool {
    return std.mem.eql(u8, name, command_name);
}

// ---------------------------------------------------------------------------
// The package's types (`src/types.ts`).
// ---------------------------------------------------------------------------

/// `ChangedFile["status"]` (`src/types.ts:8`), spelled as `STATUS_MAP` spells
/// it (`src/git-diff.ts:4-9`).
pub const Status = enum { modified, added, renamed, copied };

pub fn statusText(status: Status) []const u8 {
    return switch (status) {
        .modified => "modified",
        .added => "added",
        .renamed => "renamed",
        .copied => "copied",
    };
}

/// `LineRange` (`src/types.ts:1-4`): one changed range of the current file.
pub const Range = struct {
    start: u64,
    end: u64,
};

/// `ChangedFile` (`src/types.ts:6-10`). `changed_lines` is the optional
/// `changedLines`: null is `undefined`, an empty slice is `[]`.
pub const ChangedFile = struct {
    path: []const u8,
    status: Status,
    changed_lines: ?[]const Range = null,
};

/// `SimplifyOptions` (`src/types.ts:12-16`).
pub const Options = struct {
    /// The bare paths the user named; each is owned.
    files: [][]u8,
    /// The diff base; owned.
    ref: []u8,
    staged: bool,

    pub fn deinit(self: *Options, alloc: Allocator) void {
        for (self.files) |path| alloc.free(path);
        alloc.free(self.files);
        alloc.free(self.ref);
        self.* = undefined;
    }
};

/// The whitespace `String.prototype.trim` and `/\s+/` cover for the arguments
/// pz accepts: ASCII whitespace, which is what a command line carries.
const arg_whitespace = " \t\r\n\x0b\x0c";

/// `parseArgs` (`src/simplify-command.ts:11-28`): `--staged` sets `staged`,
/// `--ref=<ref>` replaces `ref`, and everything else is a file path.
pub fn parseArgs(alloc: Allocator, args: []const u8) Allocator.Error!Options {
    var files: std.ArrayList([]u8) = .empty;
    errdefer {
        for (files.items) |path| alloc.free(path);
        files.deinit(alloc);
    }
    var ref: []u8 = try alloc.dupe(u8, default_ref);
    errdefer alloc.free(ref);
    var staged = false;
    var tokens = std.mem.tokenizeAny(u8, args, arg_whitespace);
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "--staged")) {
            staged = true;
            continue;
        }
        if (std.mem.startsWith(u8, token, "--ref=")) {
            const value = token["--ref=".len..];
            alloc.free(ref);
            ref = try alloc.dupe(u8, value);
            continue;
        }
        const copy = try alloc.dupe(u8, token);
        errdefer alloc.free(copy);
        try files.append(alloc, copy);
    }
    return .{ .files = try files.toOwnedSlice(alloc), .ref = ref, .staged = staged };
}

pub fn freeFiles(alloc: Allocator, files: []ChangedFile) void {
    for (files) |file| {
        alloc.free(file.path);
        if (file.changed_lines) |ranges| alloc.free(ranges);
    }
    alloc.free(files);
}

// ---------------------------------------------------------------------------
// git, through one injected runner.
// ---------------------------------------------------------------------------

pub const Ran = struct {
    stdout: []u8,
    stderr: []u8,
    /// The exit code; null when the child did not exit normally.
    code: ?i32,

    pub fn deinit(self: Ran, alloc: Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }

    pub fn ok(self: Ran) bool {
        return (self.code orelse -1) == 0;
    }
};

pub const GitError = error{
    OutOfMemory,
    /// `git` could not be started at all (not on PATH, or no such cwd). Pi's
    /// `pi.exec` throws here; pz reports the package's no-files notice.
    GitUnavailable,
};

/// `pi.exec("git", argv, { cwd })` (`src/git-diff.ts:82`, `:106`, `:113`).
/// `argv` carries the program name, `git`, as its first element.
pub const Runner = struct {
    context: ?*anyopaque = null,
    run_fn: *const fn (context: ?*anyopaque, alloc: Allocator, cwd: []const u8, argv: []const []const u8) GitError!Ran,

    pub fn run(self: Runner, alloc: Allocator, cwd: []const u8, argv: []const []const u8) GitError!Ran {
        return self.run_fn(self.context, alloc, cwd, argv);
    }
};

/// The system `git`: no console window, bounded output, the run's cwd.
pub const system_runner: Runner = .{ .run_fn = runSystem };

fn runSystem(_: ?*anyopaque, alloc: Allocator, cwd: []const u8, argv: []const []const u8) GitError!Ran {
    const result = std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(max_output),
        .stderr_limit = .limited(max_output),
        .create_no_window = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GitUnavailable,
    };
    const code: ?i32 = switch (result.term) {
        .exited => |status| status,
        else => null,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .code = code };
}

// ---------------------------------------------------------------------------
// The changed files (`src/git-diff.ts`).
// ---------------------------------------------------------------------------

/// `parseDiffOutput` (`src/git-diff.ts:11-32`): one `--name-status` line per
/// file, `M\tpath`, `A\tpath`, `R100\told\tnew`, `C100\told\tnew`. Only those
/// four statuses are kept, and a rename or a copy names its new path.
pub fn parseDiffOutput(alloc: Allocator, stdout: []const u8) Allocator.Error![]ChangedFile {
    var files: std.ArrayList(ChangedFile) = .empty;
    errdefer {
        for (files.items) |file| alloc.free(file.path);
        files.deinit(alloc);
    }
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, arg_whitespace).len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const status_field = fields.next() orelse continue;
        if (status_field.len == 0) continue;
        const status: Status = switch (status_field[0]) {
            'M' => .modified,
            'A' => .added,
            'R' => .renamed,
            'C' => .copied,
            else => continue,
        };
        const first = fields.next();
        const second = fields.next();
        // `parts[2]` for a rename or a copy, `parts[1]` otherwise (`:25`).
        const path = (if (status == .renamed or status == .copied) second else first) orelse continue;
        if (path.len == 0) continue;
        const copy = try alloc.dupe(u8, path);
        errdefer alloc.free(copy);
        try files.append(alloc, .{ .path = copy, .status = status });
    }
    return files.toOwnedSlice(alloc);
}

const Hunk = struct { start: u64, count: u64 };

/// `/^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/` (`src/git-diff.ts:38`): the new
/// side of a hunk header. The old side is skipped, and the count defaults to 1.
fn parseHunk(line: []const u8) ?Hunk {
    if (!std.mem.startsWith(u8, line, "@@ -")) return null;
    var i: usize = 4;
    i = skipDigits(line, i) orelse return null;
    if (i < line.len and line[i] == ',') i = skipDigits(line, i + 1) orelse return null;
    if (!std.mem.startsWith(u8, line[i..], " +")) return null;
    i += 2;
    const start_begin = i;
    i = skipDigits(line, i) orelse return null;
    const start = std.fmt.parseInt(u64, line[start_begin..i], 10) catch return null;
    var count: u64 = 1;
    if (i < line.len and line[i] == ',') {
        i += 1;
        const count_begin = i;
        i = skipDigits(line, i) orelse return null;
        count = std.fmt.parseInt(u64, line[count_begin..i], 10) catch return null;
    }
    if (!std.mem.startsWith(u8, line[i..], " @@")) return null;
    return .{ .start = start, .count = count };
}

fn skipDigits(line: []const u8, from: usize) ?usize {
    var i = from;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    return if (i == from) null else i;
}

/// `parseChangedLines` (`src/git-diff.ts:34-55`): the new-side ranges of a
/// `--unified=0` diff. A count of zero is a pure deletion and is skipped; a
/// range that starts at or before the previous range's end plus one merges
/// into it (`:45-51`).
pub fn parseChangedLines(alloc: Allocator, stdout: []const u8) Allocator.Error![]Range {
    var ranges: std.ArrayList(Range) = .empty;
    errdefer ranges.deinit(alloc);
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const hunk = parseHunk(line) orelse continue;
        if (hunk.count == 0) continue;
        const end = std.math.add(u64, hunk.start, hunk.count - 1) catch std.math.maxInt(u64);
        if (ranges.items.len > 0) {
            const previous = &ranges.items[ranges.items.len - 1];
            if (hunk.start <= previous.end +| 1) {
                previous.end = @max(previous.end, end);
                continue;
            }
        }
        try ranges.append(alloc, .{ .start = hunk.start, .end = end });
    }
    return ranges.toOwnedSlice(alloc);
}

/// `diffArgs` (`src/git-diff.ts:57-70`): the per-file `--unified=0` diff. A
/// staged run diffs the index, except the `HEAD~1` fallback, which names its
/// own base.
fn fileDiffArgs(options: Options, ref: []const u8, path: []const u8, buf: *[8][]const u8) []const []const u8 {
    var n: usize = 0;
    buf[n] = "git";
    buf[n + 1] = "diff";
    buf[n + 2] = "--unified=0";
    buf[n + 3] = "--no-ext-diff";
    n = 4;
    buf[n] = if (options.staged and !std.mem.eql(u8, ref, fallback_ref)) "--cached" else ref;
    n += 1;
    buf[n] = "--";
    buf[n + 1] = path;
    n += 2;
    return buf[0..n];
}

/// The `--name-status` command of `getChangedFiles` (`src/git-diff.ts:99-104`).
fn nameStatusArgs(options: Options, buf: *[4][]const u8) []const []const u8 {
    buf[0] = "git";
    buf[1] = "diff";
    buf[2] = "--name-status";
    buf[3] = if (options.staged) "--cached" else options.ref;
    return buf[0..4];
}

/// `addChangedLines` (`src/git-diff.ts:72-87`): one `--unified=0` diff per
/// file, and its ranges. An added file is in scope whole, so it gets no diff.
/// A diff that fails leaves `changed_lines` null (`undefined`).
fn addChangedLines(
    alloc: Allocator,
    runner: Runner,
    cwd: []const u8,
    options: Options,
    files: []ChangedFile,
    ref: []const u8,
) GitError!void {
    for (files) |*file| {
        if (file.status == .added) continue;
        var buf: [8][]const u8 = undefined;
        const result = runner.run(alloc, cwd, fileDiffArgs(options, ref, file.path, &buf)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `pi.exec` would throw here; the package's own non-zero branch is
            // "changed lines unavailable" (`:83-85`).
            error.GitUnavailable => continue,
        };
        defer result.deinit(alloc);
        if (!result.ok()) continue;
        file.changed_lines = try parseChangedLines(alloc, result.stdout);
    }
}

/// `getChangedFiles` (`src/git-diff.ts:89-120`).
///
/// With named files each is `modified` and diffed against `options.ref`.
/// Otherwise `git diff --name-status` (`--cached` when staged) names them, and
/// when that answers nothing the package falls back to `HEAD~1` before it
/// reports `[]`.
pub fn getChangedFiles(alloc: Allocator, runner: Runner, cwd: []const u8, options: Options) GitError![]ChangedFile {
    if (options.files.len > 0) {
        const files = try alloc.alloc(ChangedFile, options.files.len);
        var built: usize = 0;
        errdefer {
            for (files[0..built]) |file| alloc.free(file.path);
            alloc.free(files);
        }
        for (options.files, files) |path, *slot| {
            slot.* = .{ .path = try alloc.dupe(u8, path), .status = .modified };
            built += 1;
        }
        // The ranges an earlier file already got are owned too.
        errdefer for (files[0..built]) |file| {
            if (file.changed_lines) |ranges| alloc.free(ranges);
        };
        try addChangedLines(alloc, runner, cwd, options, files, options.ref);
        return files;
    }

    var buf: [4][]const u8 = undefined;
    if (runner.run(alloc, cwd, nameStatusArgs(options, &buf))) |result| {
        defer result.deinit(alloc);
        if (result.ok()) {
            const files = try parseDiffOutput(alloc, result.stdout);
            if (files.len > 0) {
                errdefer freeFiles(alloc, files);
                try addChangedLines(alloc, runner, cwd, options, files, options.ref);
                return files;
            }
            freeFiles(alloc, files);
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitUnavailable => {},
    }

    // Fallback: diff against previous commit (`src/git-diff.ts:112-117`).
    if (runner.run(alloc, cwd, &.{ "git", "diff", "--name-status", fallback_ref })) |fallback| {
        defer fallback.deinit(alloc);
        if (fallback.ok()) {
            const files = try parseDiffOutput(alloc, fallback.stdout);
            errdefer freeFiles(alloc, files);
            try addChangedLines(alloc, runner, cwd, options, files, fallback_ref);
            return files;
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitUnavailable => {},
    }

    return try alloc.alloc(ChangedFile, 0);
}

// ---------------------------------------------------------------------------
// The prompt (`src/prompt-builder.ts`).
// ---------------------------------------------------------------------------

/// `formatFile`'s first branch (`src/prompt-builder.ts:4`).
fn appendAdded(alloc: Allocator, out: *std.ArrayList(u8), file: ChangedFile) Allocator.Error!void {
    const line = try std.fmt.allocPrint(alloc, "- {s} (added; entire file is in scope)", .{file.path});
    defer alloc.free(line);
    try out.appendSlice(alloc, line);
}

/// `formatFile`'s second branch (`src/prompt-builder.ts:5-7`).
fn appendUnavailable(alloc: Allocator, out: *std.ArrayList(u8), file: ChangedFile) Allocator.Error!void {
    const line = try std.fmt.allocPrint(alloc, "- {s} ({s}; changed lines unavailable — inspect git diff before editing)", .{ file.path, statusText(file.status) });
    defer alloc.free(line);
    try out.appendSlice(alloc, line);
}

/// `formatFile`'s third branch (`src/prompt-builder.ts:8-10`).
fn appendDeletionsOnly(alloc: Allocator, out: *std.ArrayList(u8), file: ChangedFile) Allocator.Error!void {
    const line = try std.fmt.allocPrint(alloc, "- {s} ({s}; deletions only — no current lines to simplify)", .{ file.path, statusText(file.status) });
    defer alloc.free(line);
    try out.appendSlice(alloc, line);
}

/// One `formatFile` line (`src/prompt-builder.ts:3-16`). A range of one line is
/// `start`; the ranges are joined with ", ".
pub fn fileLine(alloc: Allocator, file: ChangedFile) Allocator.Error![]u8 {
    if (file.status == .added) {
        return std.fmt.allocPrint(alloc, "- {s} (added; entire file is in scope)", .{file.path});
    }
    const ranges = file.changed_lines orelse
        return std.fmt.allocPrint(alloc, "- {s} ({s}; changed lines unavailable — inspect git diff before editing)", .{ file.path, statusText(file.status) });
    if (ranges.len == 0) {
        return std.fmt.allocPrint(alloc, "- {s} ({s}; deletions only — no current lines to simplify)", .{ file.path, statusText(file.status) });
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "- ");
    try out.appendSlice(alloc, file.path);
    try out.appendSlice(alloc, " (");
    try out.appendSlice(alloc, statusText(file.status));
    try out.appendSlice(alloc, "; changed lines: ");
    for (ranges, 0..) |range, index| {
        if (index != 0) try out.appendSlice(alloc, ", ");
        const text = if (range.start == range.end)
            try std.fmt.allocPrint(alloc, "{d}", .{range.start})
        else
            try std.fmt.allocPrint(alloc, "{d}-{d}", .{ range.start, range.end });
        defer alloc.free(text);
        try out.appendSlice(alloc, text);
    }
    try out.append(alloc, ')');
    return out.toOwnedSlice(alloc);
}

/// The head of `buildSimplifyPrompt` (`src/prompt-builder.ts:21-34`), up to the
/// line the file list follows.
const prompt_head =
    \\Review the following recently changed files and apply simplification improvements.
    \\
    \\## Principles
    \\
    \\- **Preserve functionality**: Never change what the code does. All existing tests must continue to pass.
    \\- **Apply project standards**: Follow any conventions from CLAUDE.md or AGENTS.md in this project.
    \\- **Enhance clarity**: Reduce unnecessary complexity and nesting, eliminate redundant code and abstractions, improve variable and function names, and consolidate related logic. Keep valuable comments that explain design rationale, business rules, non-obvious behaviour, or intent. Remove only truly redundant noise, such as `// increment i` above `i++`. Avoid nested ternary operators: prefer switch statements or if/else chains for multiple conditions.
    \\- **Maintain balance**: Do not over-simplify. Avoid overly clever solutions that are hard to understand. Do not combine too many concerns into single functions. Do not remove helpful abstractions. Prioritize readability over fewer lines.
    \\
    \\## Scope
    \\
    \\Only review and modify the changed lines listed below. Changed line numbers refer to
    \\the current file contents. You may read surrounding code for context, but must not
    \\edit it. For added files, the entire file is considered changed.
;

/// The rest of `buildSimplifyPrompt` (`src/prompt-builder.ts:36-47`). The blank
/// line that follows the file list is appended by `buildPrompt`.
const prompt_tail =
    \\## Process
    \\
    \\1. Read each file listed above and inspect its changed lines
    \\2. Identify concrete improvements within those lines (dead code, unclear names, redundant logic, inconsistent patterns)
    \\3. Apply changes one file at a time, keeping every edit within the listed line ranges
    \\4. After all changes, run existing tests to verify nothing is broken
    \\5. Summarize what you changed and why
    \\
    \\Do NOT add new features, change public APIs, or refactor code outside the listed
    \\line ranges. If a worthwhile simplification would require editing unchanged code,
    \\leave it alone and mention it in the summary instead.
;

/// `buildSimplifyPrompt` (`src/prompt-builder.ts:18-47`): the head, the file
/// list (`formatFile` per file, joined with "\n"), and the process.
pub fn buildPrompt(alloc: Allocator, files: []const ChangedFile) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, prompt_head);
    try out.append(alloc, '\n');
    for (files, 0..) |file, index| {
        if (index != 0) try out.append(alloc, '\n');
        const line = try fileLine(alloc, file);
        defer alloc.free(line);
        try out.appendSlice(alloc, line);
    }
    // The blank line between the file list and `## Process` (`:35-36`).
    try out.appendSlice(alloc, "\n\n");
    try out.appendSlice(alloc, prompt_tail);
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// The command.
// ---------------------------------------------------------------------------

/// What a `pi.exec` call needs: the runner, and the directory the package would
/// pass as `ctx.cwd`. Null uses the process cwd, which is the run's cwd (a
/// `--worktree` run moved it there before the command could run).
pub const Env = struct {
    runner: Runner = system_runner,
    cwd: ?[]const u8 = null,
};

/// The prompt `/simplify <args>` sends, or null when there is nothing to
/// review — the package's `ctx.ui.notify` case (`src/simplify-command.ts:38-44`).
pub fn promptFor(alloc: Allocator, env: Env, args: []const u8) GitError!?[]u8 {
    const owned_cwd: ?[]u8 = if (env.cwd == null)
        iog.cwdAlloc(alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // No cwd to run `git` in: the package has nothing to review.
            else => return null,
        }
    else
        null;
    defer if (owned_cwd) |cwd| alloc.free(cwd);
    const cwd = env.cwd orelse owned_cwd.?;
    var options = try parseArgs(alloc, args);
    defer options.deinit(alloc);
    const files = try getChangedFiles(alloc, env.runner, cwd, options);
    defer freeFiles(alloc, files);
    if (files.len == 0) return null;
    return try buildPrompt(alloc, files);
}

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const path_guard = @import("../core/tools/path_guard.zig");

/// A runner whose answers are scripted: it records every `git` command it saw
/// (`argv` joined with spaces) so a test can compare the package's calls.
const FakeGit = struct {
    alloc: Allocator,
    calls: std.ArrayList([]u8) = .empty,
    /// `git diff --name-status [--cached|<ref>]`
    name_status: []const u8 = "",
    name_status_code: i32 = 0,
    /// `git diff --name-status HEAD~1`
    fallback: []const u8 = "",
    fallback_code: i32 = 1,
    /// The stdout and exit code of one file's `--unified=0` diff, by path.
    per_file: []const Answer = &.{},
    /// `pi.exec` could not start git at all.
    unavailable: bool = false,

    const Answer = struct { path: []const u8, stdout: []const u8 = "", code: i32 = 0 };

    fn deinit(self: *FakeGit) void {
        for (self.calls.items) |call| self.alloc.free(call);
        self.calls.deinit(self.alloc);
    }

    fn runner(self: *FakeGit) Runner {
        return .{ .context = self, .run_fn = answer };
    }

    fn answer(context: ?*anyopaque, alloc: Allocator, cwd: []const u8, argv: []const []const u8) GitError!Ran {
        const self: *FakeGit = @ptrCast(@alignCast(context.?));
        _ = cwd;
        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(alloc);
        for (argv, 0..) |arg, index| {
            if (index != 0) try joined.append(alloc, ' ');
            try joined.appendSlice(alloc, arg);
        }
        try self.calls.append(alloc, try joined.toOwnedSlice(alloc));
        if (self.unavailable) return error.GitUnavailable;
        if (argv.len >= 3 and std.mem.eql(u8, argv[2], "--name-status")) {
            const is_fallback = argv.len >= 4 and std.mem.eql(u8, argv[3], fallback_ref);
            return .{
                .stdout = try alloc.dupe(u8, if (is_fallback) self.fallback else self.name_status),
                .stderr = try alloc.alloc(u8, 0),
                .code = if (is_fallback) self.fallback_code else self.name_status_code,
            };
        }
        const path = argv[argv.len - 1];
        for (self.per_file) |entry| {
            if (!std.mem.eql(u8, entry.path, path)) continue;
            return .{
                .stdout = try alloc.dupe(u8, entry.stdout),
                .stderr = try alloc.alloc(u8, 0),
                .code = entry.code,
            };
        }
        return .{ .stdout = try alloc.alloc(u8, 0), .stderr = try alloc.alloc(u8, 0), .code = 0 };
    }
};

fn fakeFiles(fake: *FakeGit, options: Options) ![]ChangedFile {
    return getChangedFiles(fake.alloc, fake.runner(), "/repo", options);
}

test "P25 the package's name, description and notify text are its own" {
    // `.pi-ref/packages/pi-simplify@0.2.3`, `7613250`:
    try std.testing.expectEqualStrings("simplify", command_name); // src/simplify-command.ts:9
    try std.testing.expectEqualStrings(
        "Review recently changed code for clarity, consistency, and maintainability improvements", // src/index.ts:9-10
        description,
    );
    try std.testing.expectEqualStrings(
        "No changed files found. Specify file paths or make some changes first.", // src/simplify-command.ts:39-42
        no_files_text,
    );
    try std.testing.expect(isCommand("simplify"));
    try std.testing.expect(!isCommand("simplify:status"));
    try std.testing.expectEqualStrings("HEAD", default_ref); // src/simplify-command.ts:14
}

test "P25 parseArgs reads --staged, --ref= and file paths like the package" {
    const a = std.testing.allocator;
    const Case = struct { args: []const u8, files: []const []const u8, ref: []const u8, staged: bool };
    // `parseArgs` (`src/simplify-command.ts:11-28`): `args.trim().split(/\s+/)`,
    // `--staged` sets a flag, `--ref=` replaces the ref, everything else is a
    // file path, in the order given.
    const cases = [_]Case{
        .{ .args = "", .files = &.{}, .ref = "HEAD", .staged = false },
        .{ .args = "   ", .files = &.{}, .ref = "HEAD", .staged = false },
        .{ .args = "--staged", .files = &.{}, .ref = "HEAD", .staged = true },
        .{ .args = "--ref=main", .files = &.{}, .ref = "main", .staged = false },
        .{ .args = "--ref=origin/main --staged", .files = &.{}, .ref = "origin/main", .staged = true },
        .{ .args = "src/foo.ts\tsrc/bar.ts", .files = &.{ "src/foo.ts", "src/bar.ts" }, .ref = "HEAD", .staged = false },
        .{ .args = "--ref=HEAD~3 --staged src/foo.ts", .files = &.{"src/foo.ts"}, .ref = "HEAD~3", .staged = true },
        // `--ref=` with nothing after it is the empty ref, as `token.slice(5)` is.
        .{ .args = "--ref=", .files = &.{}, .ref = "", .staged = false },
        // A token that only starts like an option is a file path.
        .{ .args = "--ref", .files = &.{"--ref"}, .ref = "HEAD", .staged = false },
    };
    for (cases) |case| {
        var parsed = try parseArgs(a, case.args);
        defer parsed.deinit(a);
        try std.testing.expectEqual(case.staged, parsed.staged);
        try std.testing.expectEqualStrings(case.ref, parsed.ref);
        try std.testing.expectEqual(case.files.len, parsed.files.len);
        for (case.files, parsed.files) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

test "P25 formatFile's four shapes are the package's" {
    const a = std.testing.allocator;
    // `formatFile` (`src/prompt-builder.ts:3-16`).
    const added = try fileLine(a, .{ .path = "docs/NEW.md", .status = .added });
    defer a.free(added);
    try std.testing.expectEqualStrings("- docs/NEW.md (added; entire file is in scope)", added); // :4

    const unavailable = try fileLine(a, .{ .path = "src/core/gone.zig", .status = .modified });
    defer a.free(unavailable);
    try std.testing.expectEqualStrings("- src/core/gone.zig (modified; changed lines unavailable — inspect git diff before editing)", unavailable); // :5-7

    const none = try allocLines(a, .{ .path = "src/app/old.zig", .status = .renamed, .changed_lines = &.{} });
    defer a.free(none.changed_lines.?);
    defer a.free(none.path);
    const deletions = try fileLine(a, none);
    defer a.free(deletions);
    try std.testing.expectEqualStrings("- src/app/old.zig (renamed; deletions only — no current lines to simplify)", deletions); // :8-10

    const one = try fileLine(a, .{ .path = "src/a.zig", .status = .modified, .changed_lines = &[_]Range{.{ .start = 7, .end = 7 }} });
    defer a.free(one);
    try std.testing.expectEqualStrings("- src/a.zig (modified; changed lines: 7)", one); // :12-15
    const many = try fileLine(a, .{ .path = "src/b.zig", .status = .copied, .changed_lines = &[_]Range{ .{ .start = 1, .end = 1 }, .{ .start = 4, .end = 9 } } });
    defer a.free(many);
    try std.testing.expectEqualStrings("- src/b.zig (copied; changed lines: 1, 4-9)", many); // :15
}

/// A `ChangedFile` the caller owns in full: the path and the ranges are copies,
/// so a test frees both.
fn allocLines(alloc: Allocator, file: ChangedFile) Allocator.Error!ChangedFile {
    var copy = file;
    copy.path = try alloc.dupe(u8, file.path);
    errdefer alloc.free(copy.path);
    if (file.changed_lines) |ranges| copy.changed_lines = try alloc.dupe(Range, ranges);
    return copy;
}

test "P25 the prompt is the package's, byte for byte" {
    const a = std.testing.allocator;
    // The file list is `buildSimplifyPrompt`'s only variable part
    // (`src/prompt-builder.ts:19`, `:35`).
    const owned = try allocLines(a, .{ .path = "src/app/old.zig", .status = .renamed, .changed_lines = &.{} });
    defer a.free(owned.changed_lines.?);
    defer a.free(owned.path);
    const files = [_]ChangedFile{
        .{ .path = "src/app/runtime.zig", .status = .modified, .changed_lines = &[_]Range{ .{ .start = 1, .end = 1 }, .{ .start = 3, .end = 5 } } },
        .{ .path = "docs/NEW.md", .status = .added },
        .{ .path = "src/core/gone.zig", .status = .modified },
        owned,
    };
    const prompt = try buildPrompt(a, &files);
    defer a.free(prompt);
    // `.pi-ref/packages/pi-simplify@0.2.3/src/prompt-builder.ts:21-47`, with the
    // file list `formatFile` produces for the four shapes above.
    const want =
        \\Review the following recently changed files and apply simplification improvements.
        \\
        \\## Principles
        \\
        \\- **Preserve functionality**: Never change what the code does. All existing tests must continue to pass.
        \\- **Apply project standards**: Follow any conventions from CLAUDE.md or AGENTS.md in this project.
        \\- **Enhance clarity**: Reduce unnecessary complexity and nesting, eliminate redundant code and abstractions, improve variable and function names, and consolidate related logic. Keep valuable comments that explain design rationale, business rules, non-obvious behaviour, or intent. Remove only truly redundant noise, such as `// increment i` above `i++`. Avoid nested ternary operators: prefer switch statements or if/else chains for multiple conditions.
        \\- **Maintain balance**: Do not over-simplify. Avoid overly clever solutions that are hard to understand. Do not combine too many concerns into single functions. Do not remove helpful abstractions. Prioritize readability over fewer lines.
        \\
        \\## Scope
        \\
        \\Only review and modify the changed lines listed below. Changed line numbers refer to
        \\the current file contents. You may read surrounding code for context, but must not
        \\edit it. For added files, the entire file is considered changed.
        \\- src/app/runtime.zig (modified; changed lines: 1, 3-5)
        \\- docs/NEW.md (added; entire file is in scope)
        \\- src/core/gone.zig (modified; changed lines unavailable — inspect git diff before editing)
        \\- src/app/old.zig (renamed; deletions only — no current lines to simplify)
        \\
        \\## Process
        \\
        \\1. Read each file listed above and inspect its changed lines
        \\2. Identify concrete improvements within those lines (dead code, unclear names, redundant logic, inconsistent patterns)
        \\3. Apply changes one file at a time, keeping every edit within the listed line ranges
        \\4. After all changes, run existing tests to verify nothing is broken
        \\5. Summarize what you changed and why
        \\
        \\Do NOT add new features, change public APIs, or refactor code outside the listed
        \\line ranges. If a worthwhile simplification would require editing unchanged code,
        \\leave it alone and mention it in the summary instead.
    ;
    try std.testing.expectEqualStrings(want, prompt);
}

test "P25 parseDiffOutput keeps M, A, R and C and the renamed target" {
    const a = std.testing.allocator;
    // `parseDiffOutput` (`src/git-diff.ts:11-32`): the status letter is
    // `STATUS_MAP`'s key (`:4-9`), a rename or a copy names its new path
    // (`:24-25`), and every other status is dropped — as is a line with no path.
    const stdout = "M\tsrc/app/runtime.zig\n" ++
        "A\tdocs/NEW.md\n" ++
        "R100\tsrc/old-name.zig\tsrc/new-name.zig\n" ++
        "C75\tsrc/copied.zig\tsrc/copied-again.zig\n" ++
        "D\tsrc/deleted.zig\n" ++
        "T\tsrc/type.zig\n" ++
        "\n" ++
        "   \n" ++
        "M\n";
    const files = try parseDiffOutput(a, stdout);
    defer freeFiles(a, files);
    try std.testing.expectEqual(@as(usize, 4), files.len);
    try std.testing.expectEqualStrings("src/app/runtime.zig", files[0].path);
    try std.testing.expectEqual(Status.modified, files[0].status);
    try std.testing.expectEqualStrings("docs/NEW.md", files[1].path);
    try std.testing.expectEqual(Status.added, files[1].status);
    try std.testing.expectEqualStrings("src/new-name.zig", files[2].path);
    try std.testing.expectEqual(Status.renamed, files[2].status);
    try std.testing.expectEqualStrings("src/copied-again.zig", files[3].path);
    try std.testing.expectEqual(Status.copied, files[3].status);
}

test "P25 parseChangedLines merges adjacent hunks and drops deletions" {
    const a = std.testing.allocator;
    // `parseChangedLines` (`src/git-diff.ts:34-55`): the new side of each hunk;
    // `+1,0` is a deletion with no current line; a hunk that starts at or before
    // the previous range's end plus one merges into it.
    const stdout =
        \\diff --git a/src/a.zig b/src/a.zig
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -3 +3 @@
        \\-old
        \\+new
        \\@@ -5,2 +5,3 @@
        \\+one
        \\+two
        \\@@ -20,4 +22,0 @@
        \\-gone
        \\@@ -30 +30 @@
        \\+late
        \\@@ -40,2 +40,2 @@ fn main() {
        \\+a
        \\+b
    ;
    const ranges = try parseChangedLines(a, stdout);
    defer a.free(ranges);
    // 3-3; 5-7 (its own range, 5 > 3 + 1); 22,0 dropped; 30-30; 40-41.
    try std.testing.expectEqual(@as(usize, 4), ranges.len);
    try std.testing.expectEqual(Range{ .start = 3, .end = 3 }, ranges[0]);
    try std.testing.expectEqual(Range{ .start = 5, .end = 7 }, ranges[1]);
    try std.testing.expectEqual(Range{ .start = 30, .end = 30 }, ranges[2]);
    try std.testing.expectEqual(Range{ .start = 40, .end = 41 }, ranges[3]);

    // A range that starts at the previous range's end plus one merges into it,
    // and so does one that starts inside it (`:45-51`).
    const merged = try parseChangedLines(a, "@@ -1 +10 @@\n@@ -5 +11,2 @@\n@@ -20 +12 @@\n");
    defer a.free(merged);
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(Range{ .start = 10, .end = 12 }, merged[0]);

    // Two ranges that are not adjacent stay apart.
    const split = try parseChangedLines(a, "@@ -1 +1 @@\n@@ -3 +3 @@\n@@ -5 +5 @@\n");
    defer a.free(split);
    try std.testing.expectEqual(@as(usize, 3), split.len);
    try std.testing.expectEqual(Range{ .start = 1, .end = 1 }, split[0]);
    try std.testing.expectEqual(Range{ .start = 3, .end = 3 }, split[1]);
    try std.testing.expectEqual(Range{ .start = 5, .end = 5 }, split[2]);

    // A line that is not a hunk header is not a range.
    const none = try parseChangedLines(a, "diff --git a/x b/x\n--- a/x\n+++ b/x\n+added\n");
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "P25 getChangedFiles runs the package's git commands, in its order" {
    const a = std.testing.allocator;
    var fake: FakeGit = .{
        .alloc = a,
        .name_status = "M\tsrc/a.zig\nA\tsrc/new.zig\n",
        .per_file = &.{
            .{ .path = "src/a.zig", .stdout = "@@ -4 +4,2 @@\n+x\n+y\n" },
        },
    };
    defer fake.deinit();
    var options = try parseArgs(a, "");
    defer options.deinit(a);
    const files = try fakeFiles(&fake, options);
    defer freeFiles(a, files);

    // `getChangedFiles`: `git diff --name-status <ref>` (`src/git-diff.ts:99-106`),
    // then one `git diff --unified=0 --no-ext-diff <ref> -- <path>` per
    // non-added file (`:57-70`, `:82`). An added file is in scope whole.
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expectEqualStrings("git diff --name-status HEAD", fake.calls.items[0]);
    try std.testing.expectEqualStrings("git diff --unified=0 --no-ext-diff HEAD -- src/a.zig", fake.calls.items[1]);

    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("src/a.zig", files[0].path);
    try std.testing.expectEqual(@as(?usize, 1), files[0].changed_lines.?.len);
    try std.testing.expectEqual(Range{ .start = 4, .end = 5 }, files[0].changed_lines.?[0]);
    try std.testing.expectEqualStrings("src/new.zig", files[1].path);
    try std.testing.expectEqual(Status.added, files[1].status);
    try std.testing.expect(files[1].changed_lines == null);

    // `--staged` diffs the index (`:63-64`, `:100-101`).
    var staged = try parseArgs(a, "--staged");
    defer staged.deinit(a);
    const staged_files = try fakeFiles(&fake, staged);
    defer freeFiles(a, staged_files);
    try std.testing.expectEqualStrings("git diff --name-status --cached", fake.calls.items[2]);
    try std.testing.expectEqualStrings("git diff --unified=0 --no-ext-diff --cached -- src/a.zig", fake.calls.items[3]);

    // `--ref=<ref>` is the base of both calls.
    var named_ref = try parseArgs(a, "--ref=origin/main");
    defer named_ref.deinit(a);
    const ref_files = try fakeFiles(&fake, named_ref);
    defer freeFiles(a, ref_files);
    try std.testing.expectEqualStrings("git diff --name-status origin/main", fake.calls.items[4]);
    try std.testing.expectEqualStrings("git diff --unified=0 --no-ext-diff origin/main -- src/a.zig", fake.calls.items[5]);

    // Named files skip the name-status call entirely: each is `modified` and
    // diffed against the ref (`:94-97`).
    var named = try parseArgs(a, "src/b.zig src/c.zig");
    defer named.deinit(a);
    const named_files = try fakeFiles(&fake, named);
    defer freeFiles(a, named_files);
    try std.testing.expectEqualStrings("git diff --unified=0 --no-ext-diff HEAD -- src/b.zig", fake.calls.items[6]);
    try std.testing.expectEqualStrings("git diff --unified=0 --no-ext-diff HEAD -- src/c.zig", fake.calls.items[7]);
    try std.testing.expectEqual(Status.modified, named_files[0].status);
    try std.testing.expect(named_files[0].changed_lines.?.len == 0);
}

test "P25 a file whose diff fails keeps the package's unavailable marker" {
    const a = std.testing.allocator;
    var fake: FakeGit = .{
        .alloc = a,
        .name_status = "M\tsrc/a.zig\nM\tsrc/b.zig\n",
        .per_file = &.{.{ .path = "src/b.zig", .code = 128 }},
    };
    defer fake.deinit();
    var options = try parseArgs(a, "");
    defer options.deinit(a);
    const files = try fakeFiles(&fake, options);
    defer freeFiles(a, files);
    // `result.code === 0 ? changedLines : file` (`src/git-diff.ts:83-85`): the
    // failed file keeps `changedLines` undefined.
    try std.testing.expectEqual(@as(?usize, 0), files[0].changed_lines.?.len);
    try std.testing.expect(files[1].changed_lines == null);
    const line = try fileLine(a, files[1]);
    defer a.free(line);
    try std.testing.expectEqualStrings("- src/b.zig (modified; changed lines unavailable — inspect git diff before editing)", line);
}

test "P25 getChangedFiles falls back to HEAD~1 and reports no files when both fail" {
    const a = std.testing.allocator;
    // `git diff --name-status HEAD` answers nothing: the package falls back to
    // `HEAD~1` (`src/git-diff.ts:107-117`), and every call after that uses it —
    // even a staged run, because `diffArgs` keeps `--cached` for a ref that is
    // not `HEAD~1` only (`:63`).
    var fake: FakeGit = .{
        .alloc = a,
        .name_status = "",
        .fallback = "M\tsrc/fallback.zig\n",
        .fallback_code = 0,
        .per_file = &.{.{ .path = "src/fallback.zig", .stdout = "@@ -9 +9 @@\n" }},
    };
    defer fake.deinit();
    var options = try parseArgs(a, "--staged");
    defer options.deinit(a);
    const files = try fakeFiles(&fake, options);
    defer freeFiles(a, files);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expectEqualStrings("git diff --name-status --cached", fake.calls.items[0]);
    try std.testing.expectEqualStrings("git diff --name-status HEAD~1", fake.calls.items[1]);
    try std.testing.expectEqualStrings("git diff --unified=0 --no-ext-diff HEAD~1 -- src/fallback.zig", fake.calls.items[2]);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqual(Range{ .start = 9, .end = 9 }, files[0].changed_lines.?[0]);

    // Both calls failing is the package's `[]`: no file, and the notify.
    var empty: FakeGit = .{ .alloc = a };
    defer empty.deinit();
    var ref_options = try parseArgs(a, "");
    defer ref_options.deinit(a);
    const none = try fakeFiles(&empty, ref_options);
    defer freeFiles(a, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expectEqual(@as(usize, 2), empty.calls.items.len);
}

test "P25 a git that cannot run at all reports the package's no-files notice" {
    const a = std.testing.allocator;
    var fake: FakeGit = .{ .alloc = a, .unavailable = true };
    defer fake.deinit();
    // `pi.exec` throws here and Pi prints an extension error; pz cannot run the
    // extension, so it reports what the package reports when a diff answers
    // nothing (`src/simplify-command.ts:38-44`), and never a prompt.
    const prompt = try promptFor(a, .{ .runner = fake.runner(), .cwd = "/repo" }, "");
    try std.testing.expect(prompt == null);
    const staged_prompt = try promptFor(a, .{ .runner = fake.runner(), .cwd = "/repo" }, "--staged");
    try std.testing.expect(staged_prompt == null);
}

/// `git <argv>` for a test fixture, with its own repository.
fn gitInTest(alloc: Allocator, dir: []const u8, argv: []const []const u8) !void {
    const ran = try std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .create_no_window = true,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer alloc.free(ran.stdout);
    defer alloc.free(ran.stderr);
    const code: i32 = switch (ran.term) {
        .exited => |status| status,
        else => -1,
    };
    if (code == 0) return;
    std.debug.print("git {s} in {s} failed ({d}):\n{s}\n", .{ argv[1], dir, code, ran.stderr });
    return error.TestGitFailed;
}

test "P25 with real git, the changed files are the repository's diff" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "kept.txt", .data = "one\ntwo\nthree\nfour\n" });
    try gitInTest(a, root, &.{ "git", "init", "-q", "-b", "main" });
    try gitInTest(a, root, &.{ "git", "config", "user.email", "p25@example.invalid" });
    try gitInTest(a, root, &.{ "git", "config", "user.name", "p25 test" });
    try gitInTest(a, root, &.{ "git", "config", "commit.gpgsign", "false" });
    try gitInTest(a, root, &.{ "git", "add", "-A" });
    try gitInTest(a, root, &.{ "git", "commit", "-q", "-m", "init" });
    // One changed line, one added file: the prompt's two shapes against git's
    // own answers.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "kept.txt", .data = "one\ntwo\nTHREE\nfour\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "fresh.txt", .data = "new\n" });
    try gitInTest(a, root, &.{ "git", "add", "fresh.txt" });

    var options = try parseArgs(a, "");
    defer options.deinit(a);
    const files = try getChangedFiles(a, system_runner, root, options);
    defer freeFiles(a, files);
    // `git diff --name-status HEAD`: the tracked edit (staged, so `M`) and the
    // added file, in git's own order.
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("fresh.txt", files[0].path);
    try std.testing.expectEqual(Status.added, files[0].status);
    try std.testing.expectEqualStrings("kept.txt", files[1].path);
    try std.testing.expectEqual(Status.modified, files[1].status);
    try std.testing.expectEqual(@as(usize, 1), files[1].changed_lines.?.len);
    try std.testing.expectEqual(Range{ .start = 3, .end = 3 }, files[1].changed_lines.?[0]);

    const prompt = try promptFor(a, .{ .cwd = root }, "");
    defer if (prompt) |text| a.free(text);
    try std.testing.expect(prompt != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt.?, "- fresh.txt (added; entire file is in scope)\n- kept.txt (modified; changed lines: 3)\n\n## Process\n") != null);

    // With nothing uncommitted, `git diff --name-status HEAD` answers nothing
    // and the package falls back to `HEAD~1` (`src/git-diff.ts:112-117`): the
    // commit just made is what `/simplify` reviews.
    try gitInTest(a, root, &.{ "git", "add", "-A" });
    try gitInTest(a, root, &.{ "git", "commit", "-q", "-m", "changed" });
    const fallback = try promptFor(a, .{ .cwd = root }, "");
    defer if (fallback) |text| a.free(text);
    try std.testing.expect(fallback != null);
    try std.testing.expect(std.mem.indexOf(u8, fallback.?, "- kept.txt (modified; changed lines: ") != null);

    // A repository with one commit and no change at all has no `HEAD~1` to
    // fall back to: the package's `[]`, and the notify.
    var solo = std.testing.tmpDir(.{});
    defer solo.cleanup();
    const solo_root = try iog.realpathAlloc(a, solo.dir, ".");
    defer a.free(solo_root);
    try solo.dir.writeFile(iog.get(), .{ .sub_path = "only.txt", .data = "only\n" });
    try gitInTest(a, solo_root, &.{ "git", "init", "-q", "-b", "main" });
    try gitInTest(a, solo_root, &.{ "git", "config", "user.email", "p25@example.invalid" });
    try gitInTest(a, solo_root, &.{ "git", "config", "user.name", "p25 test" });
    try gitInTest(a, solo_root, &.{ "git", "add", "-A" });
    try gitInTest(a, solo_root, &.{ "git", "commit", "-q", "-m", "init" });
    const quiet = try promptFor(a, .{ .cwd = solo_root }, "");
    try std.testing.expect(quiet == null);
}

test "P25 the command is published only by the run that loads the package" {
    // `Availability` of `simplify_cmd`: a native run, and a Pi run without the
    // package, have no `/simplify`; the run sets this once at startup
    // (`app/runtime.zig`).
    const before = enabled();
    defer setEnabled(before);
    setEnabled(false);
    try std.testing.expect(!enabled());
    setEnabled(true);
    try std.testing.expect(enabled());
}

