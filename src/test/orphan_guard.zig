//! Guard: a Zig file under `src/` that declares a test has to be imported, directly or through
//! other files, from a test root of `build.zig`. A file that nothing imports is compiled by
//! nobody, and its tests pass by never running.
//!
//! The check reads the source tree and follows the text of `@import("….zig")`, starting at the
//! roots. The tree is `src` under the working directory: `zig build test` runs the tests in the
//! build root, which the tests that start the built `pz` rely on as well. Run from anywhere
//! else, the guard fails, because it cannot say anything.
//!
//! It does not see a file that is imported only by a declaration nothing uses: Zig does not
//! analyse such a file either. The counts of `zig build test --summary all` are the check for
//! that. A test run that Zig takes from its cache is not a new check.
const std = @import("std");
const iog = @import("iog");

const Allocator = std.mem.Allocator;

/// The source tree, from the working directory of the tests.
const source_root = "src";

/// The files `build.zig` compiles tests from, under the source root, that collect tests.
/// `zig build test` runs the first two; `zig build perf` runs the last.
///
/// `main.zig` is not one of them. `build.zig` builds a test binary from it too, and that binary
/// runs no test: `main.zig` declares none, and a test build uses nothing of it, so Zig analyses
/// none of the files it imports (`run test success`, without a count, in
/// `zig build test --summary all`).
const roots = [_][]const u8{ "tests.zig", "tests_pty.zig", "perf_tests.zig" };

/// A file that declares tests and is left out on purpose, with the reason.
const Quarantined = struct { path: []const u8, reason: []const u8 };

/// Every entry has to stay a file with tests that no root reaches: one that is imported, has no
/// test left or is gone fails the guard, so the list cannot outlive its reasons.
const quarantine = [_]Quarantined{
    .{
        .path = "app/activity_native.zig",
        .reason = "Windows-only code that nothing imports. It does not compile for Linux (it hands a Windows HANDLE to std.Io.File, whose handle is a file descriptor there), and no Windows host was there to run its 15 tests (MW04D2) when the guard was added (2026-12-02). To end the quarantine: import it for Windows only, and run it there.",
    },
};

/// One Zig file: its path under the source root with `/`, the number of test declarations in
/// it, and the files it imports, as paths under the source root.
const File = struct {
    path: []const u8,
    tests: usize,
    imports: []const []const u8,
    reached: bool = false,
};

/// `spec` as a path under the source root, seen from the file `from`. Null when it leaves the
/// root.
fn resolve(a: Allocator, from: []const u8, spec: []const u8) Allocator.Error!?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (std.mem.lastIndexOfScalar(u8, from, '/')) |end| {
        var dirs = std.mem.splitScalar(u8, from[0..end], '/');
        while (dirs.next()) |part| try parts.append(a, part);
    }
    var segments = std.mem.splitScalar(u8, spec, '/');
    while (segments.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return null;
            parts.items.len -= 1;
            continue;
        }
        try parts.append(a, part);
    }
    return try std.mem.join(a, "/", parts.items);
}

/// What the guard needs of one file's text. A comment line and a line of a multiline string
/// (`//`, `\\`) declare and import nothing.
fn describe(a: Allocator, path: []const u8, text: []const u8) Allocator.Error!File {
    var tests: usize = 0;
    var imports: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (std.mem.startsWith(u8, line, "//") or std.mem.startsWith(u8, line, "\\\\")) continue;
        if (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "test {")) tests += 1;
        var rest = line;
        const marker = "@import(\"";
        while (std.mem.indexOf(u8, rest, marker)) |at| {
            rest = rest[at + marker.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
            const spec = rest[0..end];
            rest = rest[end..];
            if (!std.mem.endsWith(u8, spec, ".zig")) continue;
            if (try resolve(a, path, spec)) |target| try imports.append(a, target);
        }
    }
    return .{ .path = path, .tests = tests, .imports = imports.items };
}

fn indexOf(files: []const File, path: []const u8) ?usize {
    for (files, 0..) |file, at| {
        if (std.mem.eql(u8, file.path, path)) return at;
    }
    return null;
}

fn rowBefore(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// One line for every file with tests that no root reaches and that is not quarantined, for
/// every quarantine entry that is not such a file, and for every root that is not there.
/// `(none)` when there is no such line.
fn findings(a: Allocator, files: []File, root_paths: []const []const u8, held: []const Quarantined) Allocator.Error![]u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    var queue: std.ArrayList(usize) = .empty;
    for (root_paths) |root| {
        const at = indexOf(files, root) orelse {
            try rows.append(a, try std.fmt.allocPrint(a, "test root not found: {s}", .{root}));
            continue;
        };
        if (files[at].reached) continue;
        files[at].reached = true;
        try queue.append(a, at);
    }
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        for (files[queue.items[head]].imports) |path| {
            const target = indexOf(files, path) orelse continue;
            if (files[target].reached) continue;
            files[target].reached = true;
            try queue.append(a, target);
        }
    }
    for (files) |file| {
        if (file.tests == 0 or file.reached) continue;
        const listed = for (held) |entry| {
            if (std.mem.eql(u8, entry.path, file.path)) break true;
        } else false;
        if (listed) continue;
        try rows.append(a, try std.fmt.allocPrint(a, "no test root imports {s} (tests: {d})", .{ file.path, file.tests }));
    }
    for (held) |entry| {
        const stale = if (indexOf(files, entry.path)) |at| files[at].reached or files[at].tests == 0 else true;
        if (stale) try rows.append(a, try std.fmt.allocPrint(a, "quarantined, but imported, without a test or gone: {s}", .{entry.path}));
    }
    if (rows.items.len == 0) return a.dupe(u8, "(none)");
    std.mem.sort([]const u8, rows.items, {}, rowBefore);
    return std.mem.join(a, "\n", rows.items);
}

/// Every `.zig` file under `dir`, described. `prefix` is the directory's path under the source
/// root, with a trailing `/` unless it is the root itself.
fn scan(gpa: Allocator, a: Allocator, dir: std.Io.Dir, prefix: []const u8, files: *std.ArrayList(File)) anyerror!void {
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        const path = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .directory => {
                var sub = try dir.openDir(iog.get(), entry.name, .{ .iterate = true });
                defer sub.close(iog.get());
                try scan(gpa, a, sub, try std.fmt.allocPrint(a, "{s}/", .{path}), files);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                const text = try dir.readFileAlloc(iog.get(), entry.name, gpa, .limited(64 * 1024 * 1024));
                defer gpa.free(text);
                try files.append(a, try describe(a, path, text));
            },
            else => {},
        }
    }
}

test "P23 guard: imports are followed from the roots, and a quarantined file has to stay a file with tests that no root reaches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Source = struct { path: []const u8, text: []const u8 };
    const sources = [_]Source{
        // A root registers one file; a commented line registers nothing.
        .{ .path = "tests.zig", .text = "comptime {\n    _ = @import(\"a_test.zig\");\n    // _ = @import(\"commented_test.zig\");\n}\n" },
        // A file is reached through other files, and through `..`.
        .{ .path = "a_test.zig", .text = "const std = @import(\"std\");\nconst b = @import(\"sub/b.zig\");\ntest \"a\" {\n    const text =\n        \\\\const x = @import(\"text_test.zig\");\n    ;\n    _ = text;\n}\n" },
        .{ .path = "sub/b.zig", .text = "const up = @import(\"../c_test.zig\");\nconst out = @import(\"../../outside.zig\");\ntest \"b\" {}\n" },
        .{ .path = "c_test.zig", .text = "test \"c\" {}\nconst S = struct {\n    test \"nested\" {}\n};\n" },
        .{ .path = "commented_test.zig", .text = "test \"never\" {}\n" },
        .{ .path = "text_test.zig", .text = "test {\n}\n" },
        .{ .path = "held_test.zig", .text = "test \"held\" {}\n" },
        // No test: not the guard's business.
        .{ .path = "plain.zig", .text = "pub fn f() void {}\n// test \"in a comment\" {}\n" },
    };
    const Check = struct {
        fn run(arena_alloc: Allocator, listed: []const Source, root_paths: []const []const u8, held: []const Quarantined) ![]u8 {
            const files = try arena_alloc.alloc(File, listed.len);
            for (listed, files) |source, *file| file.* = try describe(arena_alloc, source.path, source.text);
            return findings(arena_alloc, files, root_paths, held);
        }
    };
    const oh = @import("ohsnap"){};

    try oh.snap(@src(),
        \\[]u8
        \\  "no test root imports commented_test.zig (tests: 1)
        \\no test root imports held_test.zig (tests: 1)
        \\no test root imports text_test.zig (tests: 1)"
    ).expectEqual(try Check.run(a, &sources, &.{"tests.zig"}, &.{}));

    try oh.snap(@src(),
        \\[]u8
        \\  "no test root imports commented_test.zig (tests: 1)
        \\no test root imports text_test.zig (tests: 1)
        \\quarantined, but imported, without a test or gone: c_test.zig
        \\quarantined, but imported, without a test or gone: gone_test.zig
        \\quarantined, but imported, without a test or gone: plain.zig
        \\test root not found: missing_root.zig"
    ).expectEqual(try Check.run(a, &sources, &.{ "tests.zig", "missing_root.zig" }, &.{
        .{ .path = "held_test.zig", .reason = "left out on purpose" },
        .{ .path = "c_test.zig", .reason = "imported after all" },
        .{ .path = "gone_test.zig", .reason = "deleted" },
        .{ .path = "plain.zig", .reason = "has no test" },
    }));

    try oh.snap(@src(),
        \\[]u8
        \\  "(none)"
    ).expectEqual(try Check.run(a, &sources, &.{ "tests.zig", "commented_test.zig", "text_test.zig" }, &.{
        .{ .path = "held_test.zig", .reason = "left out on purpose" },
    }));
}

test "P23-orphan-tests: every file under src that declares a test is imported from a test root" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var dir = try iog.cwd().openDir(iog.get(), source_root, .{ .iterate = true });
    defer dir.close(iog.get());
    var files: std.ArrayList(File) = .empty;
    try scan(gpa, a, dir, "", &files);
    // The tree is this one: it holds the guard.
    try std.testing.expect(indexOf(files.items, "test/orphan_guard.zig") != null);

    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "(none)"
    ).expectEqual(try findings(a, files.items, &roots, &quarantine));
}
