//! P3 source check: no call under `src` discards a failed lock.
//!
//! `std.Io.Mutex.lock` fails with `error.Canceled` for a canceled task that would have to wait.
//! A call that discards that goes on without the lock: it runs its critical section next to the
//! holder's and then releases a lock it never held. Thirty-three sites did. Take a short lock
//! with `lockUncancelable`, pass the error on with `try` where the wait can be long and nothing
//! has been done yet (`path_guard.CwdGuard.enter`), or handle it in a block that does not go on
//! (`event_loop.Bridge`). `lock_cancel.zig` is the helper that shows what a site does.
//!
//! A handler discards the failure when it ignores it (`catch {}`, a block that only logs or
//! assigns to `_`, or one that falls through), or when its one statement returns a value instead
//! of an error (`catch return null`, `catch return .{}`, `catch return;`): a cancel then reads as
//! an answer. An error return of `error.OutOfMemory` names a failure that did not happen and is
//! counted too. The handler is read from the whole file, so a `catch` on the next line and a
//! block over several lines are seen, with or without an error capture. A block that does more
//! than that (ends the bridge, frees what it took) is left to review.
const std = @import("std");
const iog = @import("iog");

const Allocator = std.mem.Allocator;

/// The directory the check reads, under the directory the tests run in (the tree's root).
const source_root = "src";

/// This file: it quotes the pattern.
const own_path = "test/lock_guard.zig";

const call_text = ".lock(";

/// Appends the line (1-based) of every lock call in `text` whose handler discards a failure.
fn discardLines(a: Allocator, text: []const u8, out: *std.ArrayList(usize)) !void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, call_text)) |at| {
        from = at + call_text.len;
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
        if (std.mem.indexOf(u8, text[line_start..at], "//") != null) continue;
        if (discardsAt(text, at + call_text.len - 1)) {
            try out.append(a, std.mem.count(u8, text[0..at], "\n") + 1);
        }
    }
}

/// Whether the lock call whose argument list opens at `open` has a `catch` that discards.
fn discardsAt(text: []const u8, open: usize) bool {
    const close = matching(text, open) orelse return false;
    var i = skipSpace(text, close + 1);
    if (!std.mem.startsWith(u8, text[i..], "catch")) return false;
    i = skipSpace(text, i + "catch".len);
    var capture: []const u8 = "";
    if (i < text.len and text[i] == '|') {
        const end = std.mem.indexOfScalarPos(u8, text, i + 1, '|') orelse return false;
        capture = std.mem.trim(u8, text[i + 1 .. end], " \t");
        i = skipSpace(text, end + 1);
    }
    if (i >= text.len) return false;
    if (text[i] == '{') {
        const end = matching(text, i) orelse return false;
        return discardsBody(text[i + 1 .. end], capture);
    }
    const end = statementEnd(text, i) orelse return false;
    return discardsBody(text[i..end], capture);
}

/// Whether a handler made of the statements in `body` discards the failure.
fn discardsBody(body: []const u8, capture: []const u8) bool {
    var loud: usize = 0;
    var last: []const u8 = "";
    var any_leaves = false;
    var at: usize = 0;
    while (at < body.len) {
        const end = statementEnd(body, at) orelse body.len;
        const stmt = std.mem.trim(u8, body[at..end], " \t\r\n");
        at = end + 1;
        if (stmt.len == 0 or quiet(stmt)) continue;
        loud += 1;
        last = stmt;
        if (leaves(stmt)) any_leaves = true;
    }
    if (loud == 0) return true;
    if (loud == 1 and returnsValue(last, capture)) return true;
    return !any_leaves;
}

/// A statement that does nothing about the failure: a log line or an assignment to `_`.
fn quiet(stmt: []const u8) bool {
    return std.mem.startsWith(u8, stmt, "std.log.") or std.mem.startsWith(u8, stmt, "log.") or
        std.mem.startsWith(u8, stmt, "_ =") or std.mem.startsWith(u8, stmt, "_=");
}

/// A `return` of anything but the captured error or an error that names the failure.
fn returnsValue(stmt: []const u8, capture: []const u8) bool {
    if (!std.mem.startsWith(u8, stmt, "return")) return false;
    const rest = stmt["return".len..];
    if (rest.len != 0 and (std.ascii.isAlphanumeric(rest[0]) or rest[0] == '_')) return false;
    const value = std.mem.trim(u8, rest, " \t\r\n");
    if (value.len == 0) return true;
    if (std.mem.eql(u8, value, "error.OutOfMemory")) return true;
    if (std.mem.startsWith(u8, value, "error.")) return false;
    return !(capture.len != 0 and std.mem.eql(u8, value, capture));
}

/// A statement that leaves the code after the lock call.
fn leaves(stmt: []const u8) bool {
    for ([_][]const u8{ "return", "try ", "break", "continue", "@panic", "unreachable" }) |word| {
        if (std.mem.indexOf(u8, stmt, word) != null) return true;
    }
    return false;
}

fn skipSpace(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len) : (i += 1) switch (text[i]) {
        ' ', '\t', '\r', '\n' => {},
        else => break,
    };
    return i;
}

/// The index after a string, character literal or comment that starts at `i`, or null when none
/// starts there.
fn skipLiteral(text: []const u8, i: usize) ?usize {
    const c = text[i];
    if (c == '"' or c == '\'') {
        var j = i + 1;
        while (j < text.len and text[j] != c and text[j] != '\n') : (j += 1) {
            if (text[j] == '\\') j += 1;
        }
        return @min(j + 1, text.len);
    }
    if (i + 1 < text.len and ((c == '/' and text[i + 1] == '/') or (c == '\\' and text[i + 1] == '\\'))) {
        return std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
    }
    return null;
}

/// The index of the bracket that closes the one at `open`.
fn matching(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < text.len) {
        if (skipLiteral(text, i)) |next| {
            i = next;
            continue;
        }
        switch (text[i]) {
            '(', '{', '[' => depth += 1,
            ')', '}', ']' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
        i += 1;
    }
    return null;
}

/// The index of the `;` that ends the statement starting at `from`, outside any bracket.
fn statementEnd(text: []const u8, from: usize) ?usize {
    var depth: usize = 0;
    var i = from;
    while (i < text.len) {
        if (skipLiteral(text, i)) |next| {
            i = next;
            continue;
        }
        switch (text[i]) {
            '(', '{', '[' => depth += 1,
            ')', '}', ']' => {
                if (depth == 0) return null;
                depth -= 1;
            },
            ';' => if (depth == 0) return i,
            else => {},
        }
        i += 1;
    }
    return null;
}

fn scan(gpa: Allocator, a: Allocator, dir: std.Io.Dir, prefix: []const u8, rows: *std.ArrayList([]const u8)) anyerror!void {
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        const path = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .directory => {
                var sub = try dir.openDir(iog.get(), entry.name, .{ .iterate = true });
                defer sub.close(iog.get());
                try scan(gpa, a, sub, try std.fmt.allocPrint(a, "{s}/", .{path}), rows);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                if (std.mem.eql(u8, path, own_path)) continue;
                const text = try dir.readFileAlloc(iog.get(), entry.name, gpa, .limited(64 * 1024 * 1024));
                defer gpa.free(text);
                var lines: std.ArrayList(usize) = .empty;
                try discardLines(a, text, &lines);
                for (lines.items) |number| try rows.append(a, try std.fmt.allocPrint(a, "{s}:{d}", .{ path, number }));
            },
            else => {},
        }
    }
}

fn rowBefore(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

test "P3-lock guard: which handlers discard a failed lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Sample = struct { label: []const u8, text: []const u8 };
    var out: std.ArrayList(u8) = .empty;
    for ([_]Sample{
        .{ .label = "catch {}", .text = "        self.mu.lock(iog.get()) catch {};" },
        .{ .label = "catch { } with CRLF", .text = "    mu.lock(io) catch { };\r\n" },
        .{ .label = "lockUncancelable", .text = "        self.mu.lockUncancelable(iog.get());" },
        .{ .label = "try", .text = "        try mu.lock(iog.get());" },
        .{ .label = "catch return error.LockFailed", .text = "        self.mu.lock(iog.get()) catch return error.LockFailed;" },
        .{ .label = "a block that ends the bridge", .text = "        b.mu.lock(iog.get()) catch {\n            b.finish(false);\n            return false;\n        };" },
        .{ .label = "catch |err| return err", .text = "        self.file.lock(.exclusive) catch |err| return err;" },
        .{ .label = "unlock catch {}", .text = "    doc.unlock(io) catch {};" },
        .{ .label = "in a comment", .text = "    // mu.lock(io) catch {};" },
        .{ .label = "catch return null", .text = "        self.mu.lock(iog.get()) catch return null;" },
        .{ .label = "catch return;", .text = "        self.mu.lock(iog.get()) catch return;" },
        .{ .label = "catch return a field", .text = "        self.mu.lock(iog.get()) catch return self.spawn_count;" },
        .{ .label = "catch return error.OutOfMemory", .text = "        self.mu.lock(iog.get()) catch return error.OutOfMemory;" },
        .{ .label = "over four lines, return .{}", .text = "        self.mu.lock(\n            iog.get(),\n        ) catch\n            return .{};" },
        .{ .label = "catch |err| log and return", .text = "        self.mu.lock(iog.get()) catch |err| {\n            std.log.warn(\"lock: {s}\", .{@errorName(err)});\n            return;\n        };" },
        .{ .label = "catch |e| _ = e", .text = "        self.mu.lock(iog.get()) catch |e| {\n            _ = e;\n        };" },
        .{ .label = "catch |e| falls through", .text = "        self.mu.lock(iog.get()) catch |e| {\n            note(e);\n        };\n        work();" },
        .{ .label = "catch |err| clean up and return err", .text = "        self.mu.lock(iog.get()) catch |err| {\n            cleanup();\n            return err;\n        };" },
    }) |sample| {
        var lines: std.ArrayList(usize) = .empty;
        try discardLines(a, sample.text, &lines);
        try out.print(a, "{s}{s}\n", .{ if (lines.items.len != 0) "discards: " else "fine:     ", sample.label });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "discards: catch {}
        \\discards: catch { } with CRLF
        \\fine:     lockUncancelable
        \\fine:     try
        \\fine:     catch return error.LockFailed
        \\fine:     a block that ends the bridge
        \\fine:     catch |err| return err
        \\fine:     unlock catch {}
        \\fine:     in a comment
        \\discards: catch return null
        \\discards: catch return;
        \\discards: catch return a field
        \\discards: catch return error.OutOfMemory
        \\discards: over four lines, return .{}
        \\discards: catch |err| log and return
        \\discards: catch |e| _ = e
        \\discards: catch |e| falls through
        \\fine:     catch |err| clean up and return err
        \\"
    ).expectEqual(out.items);
}

test "P3-lock-discard: no call under src discards a failed lock" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var dir = try iog.cwd().openDir(iog.get(), source_root, .{ .iterate = true });
    defer dir.close(iog.get());
    var rows: std.ArrayList([]const u8) = .empty;
    try scan(gpa, a, dir, "", &rows);
    std.mem.sort([]const u8, rows.items, {}, rowBefore);
    const listed: []u8 = if (rows.items.len == 0) try a.dupe(u8, "(none)") else try std.mem.join(a, "\n", rows.items);

    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "(none)"
    ).expectEqual(listed);
}
