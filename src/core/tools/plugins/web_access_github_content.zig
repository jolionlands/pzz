//! Source checkout rendering, github-extract.ts:630-883.
const std = @import("std");
const iog = @import("iog");
const github = @import("web_access_github.zig");
const uni = @import("web_access_unicode.zig");
const jstext = @import("../../jstext.zig");
const Allocator = std.mem.Allocator;
const tail = "Use `read` and `bash` tools at the path above to explore further.";
const noise = std.StaticStringMap(void).initComptime(.{
    .{ "node_modules", {} }, .{ "vendor", {} }, .{ ".next", {} },   .{ "dist", {} },        .{ "build", {} },         .{ "__pycache__", {} },
    .{ ".venv", {} },        .{ "venv", {} },   .{ ".tox", {} },    .{ ".mypy_cache", {} }, .{ ".pytest_cache", {} }, .{ "target", {} },
    .{ ".gradle", {} },      .{ ".idea", {} },  .{ ".vscode", {} },
});
const binary_extensions = std.StaticStringMap(void).initComptime(.{
    .{ ".png", {} },    .{ ".jpg", {} }, .{ ".jpeg", {} },    .{ ".gif", {} },   .{ ".bmp", {} }, .{ ".ico", {} },   .{ ".webp", {} }, .{ ".svg", {} },  .{ ".tiff", {} }, .{ ".tif", {} },
    .{ ".mp3", {} },    .{ ".mp4", {} }, .{ ".avi", {} },     .{ ".mov", {} },   .{ ".mkv", {} }, .{ ".flv", {} },   .{ ".wmv", {} },  .{ ".wav", {} },  .{ ".ogg", {} },  .{ ".webm", {} },
    .{ ".flac", {} },   .{ ".aac", {} }, .{ ".zip", {} },     .{ ".tar", {} },   .{ ".gz", {} },  .{ ".bz2", {} },   .{ ".xz", {} },   .{ ".7z", {} },   .{ ".rar", {} },  .{ ".zst", {} },
    .{ ".exe", {} },    .{ ".dll", {} }, .{ ".so", {} },      .{ ".dylib", {} }, .{ ".bin", {} }, .{ ".o", {} },     .{ ".a", {} },    .{ ".lib", {} },  .{ ".woff", {} }, .{ ".woff2", {} },
    .{ ".ttf", {} },    .{ ".otf", {} }, .{ ".eot", {} },     .{ ".pdf", {} },   .{ ".doc", {} }, .{ ".docx", {} },  .{ ".xls", {} },  .{ ".xlsx", {} }, .{ ".ppt", {} },  .{ ".pptx", {} },
    .{ ".sqlite", {} }, .{ ".db", {} },  .{ ".sqlite3", {} }, .{ ".pyc", {} },   .{ ".pyo", {} }, .{ ".class", {} }, .{ ".jar", {} },  .{ ".war", {} },  .{ ".iso", {} },  .{ ".img", {} },
    .{ ".dmg", {} },
});
fn within(root: []const u8, path: []const u8) bool {
    return std.mem.eql(u8, root, path) or (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == std.fs.path.sep);
}
pub fn safePath(a: Allocator, root: []const u8, relative: []const u8) Allocator.Error!?[]const u8 {
    const candidate = try std.fs.path.resolve(a, &.{ root, relative });
    if (!within(root, candidate)) return null;
    _ = iog.statFile(iog.cwd(), candidate) catch |err| return if (err == error.FileNotFound) candidate else null;
    const real_root = iog.realpathAlloc(a, iog.cwd(), root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const real = iog.realpathAlloc(a, iog.cwd(), candidate) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (within(real_root, real)) candidate else null;
}
const Name = struct {
    text: []const u8,
    units: []const u16,
    fn less(_: void, lhs: Name, rhs: Name) bool {
        return std.mem.order(u16, lhs.units, rhs.units) == .lt;
    }
};
fn names(a: Allocator, path: []const u8) Allocator.Error!?[]Name {
    const dir = std.Io.Dir.openDirAbsolute(iog.get(), path, .{ .iterate = true }) catch return null;
    defer dir.close(iog.get());
    var list: std.ArrayList(Name) = .empty;
    var it = dir.iterate();
    while (it.next(iog.get()) catch return null) |entry| {
        const text = try uni.jsDecodeUtf8(a, entry.name);
        try list.append(a, .{ .text = text, .units = try uni.utf16FromUtf8(a, text) });
    }
    std.mem.sort(Name, list.items, {}, Name.less);
    return list.items;
}
fn walk(a: Allocator, root: []const u8, dir: []const u8, rel: []const u8, lines: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (lines.items.len >= 200) return;
    const items = try names(a, dir) orelse return;
    for (items) |item| {
        if (lines.items.len >= 200) return;
        if (std.mem.eql(u8, item.text, ".git")) continue;
        const child_rel = if (rel.len == 0) item.text else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, item.text });
        const safe = try safePath(a, root, child_rel) orelse {
            try lines.append(a, try std.fmt.allocPrint(a, "{s}  [outside repo skipped]", .{child_rel}));
            continue;
        };
        const stat = iog.statFile(iog.cwd(), safe) catch continue;
        if (stat.kind == .directory) {
            if (noise.has(item.text)) {
                try lines.append(a, try std.fmt.allocPrint(a, "{s}/  [skipped]", .{child_rel}));
                continue;
            }
            try lines.append(a, try std.fmt.allocPrint(a, "{s}/", .{child_rel}));
            try walk(a, root, safe, child_rel, lines);
        } else try lines.append(a, child_rel);
    }
}
fn tree(a: Allocator, root: []const u8) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    try walk(a, root, root, "", &lines);
    if (lines.items.len >= 200) try lines.append(a, "... (truncated at 200 entries)");
    return std.mem.join(a, "\n", lines.items);
}
fn fileSize(a: Allocator, bytes: u64) Allocator.Error![]const u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} B", .{bytes});
    const b: f64 = @floatFromInt(bytes);
    const divisor: f64 = if (bytes < 1024 * 1024) 1024 else 1024 * 1024;
    var buffer: [128]u8 = undefined;
    const rounded = jstext.toFixed(&buffer, b / divisor, 1) catch unreachable;
    return std.fmt.allocPrint(a, "{s} {s}", .{ rounded, if (bytes < 1024 * 1024) "KB" else "MB" });
}
fn listing(a: Allocator, root: []const u8, sub: []const u8) Allocator.Error![]const u8 {
    const target = try safePath(a, root, sub) orelse return "(path escapes repository root)";
    const items = try names(a, target) orelse return "(directory not readable)";
    var lines: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if (std.mem.eql(u8, item.text, ".git")) continue;
        const rel = if (sub.len == 0) item.text else try std.fmt.allocPrint(a, "{s}/{s}", .{ sub, item.text });
        const safe = try safePath(a, root, rel) orelse {
            try lines.append(a, try std.fmt.allocPrint(a, "  {s}  (outside repo)", .{item.text}));
            continue;
        };
        const stat = iog.statFile(iog.cwd(), safe) catch {
            try lines.append(a, try std.fmt.allocPrint(a, "  {s}  (unreadable)", .{item.text}));
            continue;
        };
        try lines.append(a, if (stat.kind == .directory) try std.fmt.allocPrint(a, "  {s}/", .{item.text}) else try std.fmt.allocPrint(a, "  {s}  ({s})", .{ item.text, try fileSize(a, stat.size) }));
    }
    return std.mem.join(a, "\n", lines.items);
}
fn readText(a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    const file = iog.openFileAbsolute(path, .{}) catch return null;
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(a, file, std.math.maxInt(usize)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return try uni.jsDecodeUtf8(a, bytes);
}
fn readme(a: Allocator, root: []const u8) Allocator.Error!?[]const u8 {
    for ([_][]const u8{ "README.md", "readme.md", "README", "README.txt", "README.rst" }) |name| {
        const path = try safePath(a, root, name) orelse continue;
        const text = try readText(a, path) orelse continue;
        const clipped = try uni.jsSlice(a, text, 8192);
        return if (clipped.truncated) try std.fmt.allocPrint(a, "{s}\n\n[README truncated at 8K chars]", .{clipped.text}) else clipped.text;
    }
    return null;
}
fn isBinary(a: Allocator, path: []const u8) Allocator.Error!bool {
    if (binary_extensions.has(try std.ascii.allocLowerString(a, std.fs.path.extension(path)))) return true;
    const file = iog.openFileAbsolute(path, .{}) catch return false;
    defer iog.close(file);
    var buffer: [512]u8 = undefined;
    const n = iog.fileRead(file, &buffer) catch return false;
    return std.mem.indexOfScalar(u8, buffer[0..n], 0) != null;
}
pub fn generate(a: Allocator, root: []const u8, info: github.Info) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "Repository cloned to: {s}", .{root}), "" });
    if (info.kind == .root) {
        try lines.appendSlice(a, &.{ "## Structure", try tree(a, root), "" });
        if (try readme(a, root)) |r| if (r.len != 0) try lines.appendSlice(a, &.{ "## README.md", r, "" });
        try lines.append(a, tail);
        return std.mem.join(a, "\n", lines.items);
    }
    const path = try safePath(a, root, info.path);
    const exists = if (path) |p| iog.pathExistsAbsolute(p) else false;
    if (!exists) {
        try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "Path `{s}` not found in clone. Showing repository root instead.", .{info.path}), "", "## Structure", try tree(a, root), "", tail });
        return std.mem.join(a, "\n", lines.items);
    }
    if (info.kind == .tree) {
        try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "## {s}", .{if (info.path.len == 0) "/" else info.path}), try listing(a, root, info.path), "", tail });
        return std.mem.join(a, "\n", lines.items);
    }
    const stat = iog.statFile(iog.cwd(), path.?) catch |err| {
        try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "Could not inspect `{s}`: {s}", .{ info.path, @errorName(err) }), "", tail });
        return std.mem.join(a, "\n", lines.items);
    };
    if (stat.kind == .directory) {
        try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "## {s}", .{if (info.path.len == 0) "/" else info.path}), try listing(a, root, info.path), "", tail });
        return std.mem.join(a, "\n", lines.items);
    }
    if (try isBinary(a, path.?)) {
        const ext = std.fs.path.extension(info.path);
        try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "## {s}", .{info.path}), try std.fmt.allocPrint(a, "Binary file ({s}, {s}). Use `read` or `bash` tools at the path above to inspect.", .{ if (ext.len != 0) ext[1..] else "", try fileSize(a, stat.size) }) });
        return std.mem.join(a, "\n", lines.items);
    }
    const body = try readText(a, path.?) orelse {
        try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "Could not read `{s}` as UTF-8 text.", .{info.path}), "", tail });
        return std.mem.join(a, "\n", lines.items);
    };
    const clipped = try uni.jsSlice(a, body, 100_000);
    try lines.appendSlice(a, &.{ try std.fmt.allocPrint(a, "## {s}", .{info.path}), clipped.text });
    if (clipped.truncated) try lines.appendSlice(a, &.{ "", try std.fmt.allocPrint(a, "[File truncated at 100K chars. Full file: {s}]", .{path.?}) });
    try lines.appendSlice(a, &.{ "", tail });
    return std.mem.join(a, "\n", lines.items);
}
