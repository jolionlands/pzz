//! Native Begin/End Patch engine. All effects go through a guarded adapter.
const std = @import("std");
const matching = @import("patch/matching.zig");

pub const Action = enum { read, create, write, delete };
pub const Kind = enum { add, update, delete };
pub const Op = struct {
    kind: Kind,
    path: []const u8,
    moved_to: ?[]const u8 = null,
    contents: []const u8 = "",
    chunks: []const Chunk = &.{},
};
const Chunk = struct {
    context: ?[]const u8,
    old: []const []const u8,
    new: []const []const u8,
    eof: bool,
};
pub const Patch = struct {
    alloc: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    ops: []Op,
    details_json: []const u8,
    input_bytes: usize,

    pub fn deinit(self: *Patch) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
pub const Output = struct {
    alloc: std.mem.Allocator,
    text: []u8,
    details_json: []u8,

    pub fn deinit(self: *Output) void {
        self.alloc.free(self.text);
        self.alloc.free(self.details_json);
        self.* = undefined;
    }
};
pub const Diagnostic = struct {
    alloc: std.mem.Allocator,
    message: ?[]u8 = null,
    buffer: ?[]u8 = null,

    pub fn init(alloc: std.mem.Allocator) Diagnostic {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Diagnostic) void {
        if (self.buffer) |buffer| self.alloc.free(buffer) else if (self.message) |message| self.alloc.free(message);
        self.* = undefined;
    }

    fn clear(self: *Diagnostic) void {
        if (self.buffer == null) if (self.message) |message| self.alloc.free(message);
        self.message = null;
    }

    fn reserve(self: *Diagnostic, capacity: usize) !void {
        self.clear();
        if (self.buffer) |buffer| if (buffer.len >= capacity) return;
        const next = try self.alloc.alloc(u8, capacity);
        if (self.buffer) |buffer| self.alloc.free(buffer);
        self.buffer = next;
    }

    fn report(self: *Diagnostic, comptime format: []const u8, args: anytype) !void {
        if (self.buffer) |buffer| {
            if (std.fmt.bufPrint(buffer, format, args)) |message| {
                self.message = message;
                return;
            } else |err| switch (err) {
                error.NoSpaceLeft => {},
            }
        }
        const next = try std.fmt.allocPrint(self.alloc, format, args);
        if (self.buffer) |buffer| self.alloc.free(buffer) else self.clear();
        self.buffer = null;
        self.message = next;
    }

    fn append(self: *Diagnostic, text: []const u8) !void {
        const old = self.message orelse "";
        if (self.buffer) |buffer| {
            if (text.len > buffer.len - old.len) return error.NoSpaceLeft;
            @memcpy(buffer[old.len..][0..text.len], text);
            self.message = buffer[0 .. old.len + text.len];
        } else {
            const next = try std.mem.concat(self.alloc, u8, &.{ old, text });
            self.clear();
            self.message = next;
        }
    }
};

pub fn parse(alloc: std.mem.Allocator, input: []const u8, diagnostic: *Diagnostic) !Patch {
    diagnostic.clear();
    if (!std.unicode.utf8ValidateSlice(input)) {
        try diagnostic.report("Invalid patch: input is not valid UTF-8", .{});
        return error.InvalidPatch;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const owned = try a.dupe(u8, matching.trim(input));
    var line_list: std.ArrayListUnmanaged([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, owned, '\n');
    while (split.next()) |line| try line_list.append(a, if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line);
    var lines = line_list.items;
    if (!boundaries(lines)) {
        if (lines.len >= 4 and heredoc(lines[0]) and std.mem.endsWith(u8, lines[lines.len - 1], "EOF")) {
            lines = lines[1 .. lines.len - 1];
        }
        if (!boundaries(lines)) {
            if (lines.len > 0 and matching.trim(lines[0]).len > 0 and !std.mem.eql(u8, matching.trim(lines[0]), "*** Begin Patch")) {
                try diagnostic.report("Invalid patch: The first line of the patch must be '*** Begin Patch'", .{});
            } else {
                try diagnostic.report("Invalid patch: The last line of the patch must be '*** End Patch'", .{});
            }
            return error.InvalidPatch;
        }
    }
    const end = lines.len - 1;
    var ops: std.ArrayListUnmanaged(Op) = .empty;
    var i: usize = 1;
    while (i < end) {
        const header = matching.trim(lines[i]);
        const line_no = i + 1;
        const kind = headerKind(header) orelse {
            try diagnostic.report("Invalid patch hunk on line {d}: '{s}' is not a valid hunk header. Valid hunk headers: '*** Add File: {{path}}', '*** Delete File: {{path}}', '*** Update File: {{path}}'", .{ line_no, header });
            return error.InvalidPatch;
        };
        const path = header[prefix(kind).len..];
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) {
            try diagnostic.report("Invalid patch hunk on line {d}: file path is empty or contains NUL", .{line_no});
            return error.InvalidPatch;
        }
        i += 1;
        var op: Op = .{ .kind = kind, .path = path };
        switch (kind) {
            .add => {
                var contents: std.ArrayListUnmanaged(u8) = .empty;
                while (i < end and std.mem.startsWith(u8, lines[i], "+")) : (i += 1) {
                    try contents.appendSlice(a, lines[i][1..]);
                    try contents.append(a, '\n');
                }
                op.contents = try contents.toOwnedSlice(a);
            },
            .delete => {},
            .update => {
                if (i < end and std.mem.startsWith(u8, lines[i], "*** Move to: ")) {
                    const moved = lines[i]["*** Move to: ".len..];
                    if (matching.trim(moved).len == 0 or std.mem.indexOfScalar(u8, moved, 0) != null) {
                        try diagnostic.report("Invalid patch hunk on line {d}: move path is empty or contains NUL", .{i + 1});
                        return error.InvalidPatch;
                    }
                    op.moved_to = moved;
                    i += 1;
                }
                var chunks: std.ArrayListUnmanaged(Chunk) = .empty;
                while (i < end) {
                    if (matching.trim(lines[i]).len == 0) {
                        i += 1;
                        continue;
                    }
                    if (std.mem.startsWith(u8, lines[i], "***")) break;
                    try chunks.append(a, try parseChunk(a, lines[0..end], &i, chunks.items.len == 0, diagnostic));
                }
                if (chunks.items.len == 0) {
                    try diagnostic.report("Invalid patch hunk on line {d}: Update file hunk for path '{s}' is empty", .{ line_no, path });
                    return error.InvalidPatch;
                }
                op.chunks = try chunks.toOwnedSlice(a);
            },
        }
        try ops.append(a, op);
    }
    // Finish all allocations before copying the arena's ownership state into
    // the returned value. A later arena allocation can prepend a new buffer.
    const owned_ops = try ops.toOwnedSlice(a);
    const details = try metadata(a, input);
    return .{ .alloc = alloc, .arena = arena, .ops = owned_ops, .details_json = details, .input_bytes = input.len };
}

pub fn execute(fs: anytype, alloc: std.mem.Allocator, patch: *const Patch, diagnostic: *Diagnostic) !Output {
    diagnostic.clear();
    // Reserve error storage before effects, so a later allocation failure can
    // still report the earlier completed operations without allocating.
    const reserve = try std.math.add(usize, try std.math.mul(usize, patch.input_bytes, 3), 4096);
    try diagnostic.reserve(reserve);
    fs.checkCancelled() catch |err| {
        try diagnostic.report("Patch cancelled before preflight: {s}", .{@errorName(err)});
        return err;
    };
    if (patch.ops.len == 0) {
        try diagnostic.report("No files were modified.", .{});
        return error.ApplyFailed;
    }
    const moves = try alloc.alloc(bool, patch.ops.len);
    defer alloc.free(moves);
    for (patch.ops, 0..) |op, n| {
        moves[n] = false;
        switch (op.kind) {
            .add => try authorize(fs, op.path, .create, diagnostic),
            .delete => try authorize(fs, op.path, .delete, diagnostic),
            .update => {
                try authorize(fs, op.path, .read, diagnostic);
                if (op.moved_to) |destination| {
                    moves[n] = !(fs.samePath(op.path, destination) catch |err| {
                        try diagnostic.report("Failed to compare move paths '{s}' and '{s}': {s}", .{ op.path, destination, @errorName(err) });
                        return err;
                    });
                    if (moves[n]) {
                        try authorize(fs, op.path, .delete, diagnostic);
                        try authorize(fs, destination, .create, diagnostic);
                    } else {
                        try authorize(fs, op.path, .write, diagnostic);
                        // Authorize the spelled destination as well, even if it
                        // aliases the source, before using the source handle.
                        try authorize(fs, destination, .write, diagnostic);
                    }
                } else try authorize(fs, op.path, .write, diagnostic);
            },
        }
    }
    const effects = try alloc.alloc(Effect, patch.ops.len);
    defer alloc.free(effects);
    var completed: usize = 0;
    // Allocate returned bytes before any filesystem mutation.
    const text = try successText(alloc, patch.ops, moves);
    errdefer alloc.free(text);
    const details = try alloc.dupe(u8, patch.details_json);
    errdefer alloc.free(details);
    for (patch.ops, 0..) |op, n| {
        fs.checkCancelled() catch |err| {
            try diagnostic.report("Patch cancelled before '{s}': {s}", .{ op.path, @errorName(err) });
            try appendEffects(diagnostic, effects[0..completed]);
            return err;
        };
        applyOne(fs, alloc, op, moves[n], effects, &completed, diagnostic) catch |err| {
            if (diagnostic.message == null) try diagnostic.report("Patch failed for '{s}': {s}", .{ op.path, @errorName(err) });
            try appendEffects(diagnostic, effects[0..completed]);
            return err;
        };
    }
    return .{ .alloc = alloc, .text = text, .details_json = details };
}

fn boundaries(lines: []const []const u8) bool {
    return lines.len >= 2 and std.mem.eql(u8, matching.trim(lines[0]), "*** Begin Patch") and std.mem.eql(u8, matching.trim(lines[lines.len - 1]), "*** End Patch");
}

fn heredoc(text: []const u8) bool {
    return (std.StaticStringMap(void).initComptime(.{ .{ "<<EOF", {} }, .{ "<<'EOF'", {} }, .{ "<<\"EOF\"", {} } })).has(text);
}

fn prefix(kind: Kind) []const u8 {
    return switch (kind) {
        .add => "*** Add File: ",
        .update => "*** Update File: ",
        .delete => "*** Delete File: ",
    };
}

fn headerKind(text: []const u8) ?Kind {
    for (std.enums.values(Kind)) |kind| if (std.mem.startsWith(u8, text, prefix(kind))) return kind;
    return null;
}

fn parseChunk(a: std.mem.Allocator, lines: []const []const u8, position: *usize, first: bool, diagnostic: *Diagnostic) !Chunk {
    const start = position.*;
    var context: ?[]const u8 = null;
    if (std.mem.eql(u8, lines[position.*], "@@")) {
        position.* += 1;
    } else if (std.mem.startsWith(u8, lines[position.*], "@@ ")) {
        context = lines[position.*][3..];
        position.* += 1;
    } else if (!first) {
        try diagnostic.report("Invalid patch hunk on line {d}: Expected update hunk to start with a @@ context marker, got: '{s}'", .{ start + 1, lines[start] });
        return error.InvalidPatch;
    }
    if (position.* >= lines.len) {
        try diagnostic.report("Invalid patch hunk on line {d}: Update hunk does not contain any lines", .{start + 2});
        return error.InvalidPatch;
    }
    var old: std.ArrayListUnmanaged([]const u8) = .empty;
    var new: std.ArrayListUnmanaged([]const u8) = .empty;
    var consumed: usize = 0;
    var eof = false;
    while (position.* < lines.len) {
        const line = lines[position.*];
        if (std.mem.eql(u8, line, "*** End of File")) {
            if (consumed == 0) {
                try diagnostic.report("Invalid patch hunk on line {d}: Update hunk does not contain any lines", .{start + 2});
                return error.InvalidPatch;
            }
            eof = true;
            position.* += 1;
            break;
        }
        if (line.len == 0) {
            try old.append(a, "");
            try new.append(a, "");
        } else switch (line[0]) {
            ' ' => {
                try old.append(a, line[1..]);
                try new.append(a, line[1..]);
            },
            '-' => try old.append(a, line[1..]),
            '+' => try new.append(a, line[1..]),
            else => {
                if (consumed != 0) break;
                try diagnostic.report("Invalid patch hunk on line {d}: Unexpected line found in update hunk: '{s}'. Every line should start with ' ' (context line), '+' (added line), or '-' (removed line)", .{ start + 2, line });
                return error.InvalidPatch;
            },
        }
        consumed += 1;
        position.* += 1;
    }
    return .{ .context = context, .old = try old.toOwnedSlice(a), .new = try new.toOwnedSlice(a), .eof = eof };
}

const MetaOp = struct { type: Kind, path: []const u8, movedTo: ?[]const u8 = null };

fn metadata(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var ops: std.ArrayListUnmanaged(MetaOp) = .empty;
    var deleted: std.ArrayListUnmanaged([]const u8) = .empty;
    var last_update: ?usize = null;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
        var matched = false;
        for (std.enums.values(Kind)) |kind| {
            const marker = prefix(kind)[0 .. prefix(kind).len - 1];
            if (!std.mem.startsWith(u8, line, marker)) continue;
            const path = matching.trim(line[marker.len..]);
            if (path.len == 0) continue;
            try ops.append(alloc, .{ .type = kind, .path = path });
            last_update = if (kind == .update) ops.items.len - 1 else null;
            if (kind == .delete) {
                var duplicate = false;
                for (deleted.items) |prior| if (std.mem.eql(u8, prior, path)) {
                    duplicate = true;
                    break;
                };
                if (!duplicate) try deleted.append(alloc, path);
            }
            matched = true;
            break;
        }
        if (!matched and std.mem.startsWith(u8, line, "*** Move to:")) {
            const destination = matching.trim(line["*** Move to:".len..]);
            if (destination.len != 0) if (last_update) |index| {
                ops.items[index].movedTo = destination;
            };
        }
    }
    return std.json.Stringify.valueAlloc(alloc, .{ .v = @as(u8, 1), .parsed = .{ .ops = ops.items, .deletedPaths = deleted.items } }, .{ .emit_null_optional_fields = false });
}

const Effect = struct { kind: Kind, path: []const u8 };

fn mark(kind: Kind) u8 {
    return switch (kind) {
        .add => 'A',
        .update => 'M',
        .delete => 'D',
    };
}

fn successText(alloc: std.mem.Allocator, ops: []const Op, moves: []const bool) ![]u8 {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.appendSlice(alloc, "Success. Updated the following files:\n");
    for ([_]Kind{ .add, .update, .delete }) |kind| {
        for (ops, 0..) |op, i| {
            if (op.kind != kind) continue;
            try text.append(alloc, mark(kind));
            try text.append(alloc, ' ');
            try text.appendSlice(alloc, if (moves[i]) op.moved_to.? else op.path);
            try text.append(alloc, '\n');
        }
    }
    return text.toOwnedSlice(alloc);
}

fn authorize(fs: anytype, path: []const u8, action: Action, diagnostic: *Diagnostic) !void {
    fs.validate(path, action) catch |err| {
        try diagnostic.report("Patch authorization failed for '{s}' ({s}): {s}", .{ path, @tagName(action), @errorName(err) });
        return err;
    };
}

fn appendEffects(diagnostic: *Diagnostic, effects: []const Effect) !void {
    if (effects.len == 0) return;
    try diagnostic.append("\nCompleted filesystem effects before failure:\n");
    for (effects) |effect| {
        const marker = [_]u8{ mark(effect.kind), ' ' };
        try diagnostic.append(&marker);
        try diagnostic.append(effect.path);
        try diagnostic.append("\n");
    }
}

fn beforeMutation(fs: anytype, path: []const u8, diagnostic: *Diagnostic) !void {
    fs.checkCancelled() catch |err| {
        try diagnostic.report("Patch cancelled before modifying '{s}': {s}", .{ path, @errorName(err) });
        return err;
    };
}

fn applyOne(fs: anytype, alloc: std.mem.Allocator, op: Op, moving: bool, effects: []Effect, completed: *usize, diagnostic: *Diagnostic) !void {
    switch (op.kind) {
        .add => {
            try beforeMutation(fs, op.path, diagnostic);
            fs.create(op.path, op.contents) catch |err| {
                try diagnostic.report("Failed to write file {s}: {s}", .{ op.path, @errorName(err) });
                return err;
            };
            effects[completed.*] = .{ .kind = .add, .path = op.path };
            completed.* += 1;
        },
        .delete => {
            try beforeMutation(fs, op.path, diagnostic);
            fs.remove(op.path) catch |err| {
                try diagnostic.report("Failed to delete file {s}: {s}", .{ op.path, @errorName(err) });
                return err;
            };
            effects[completed.*] = .{ .kind = .delete, .path = op.path };
            completed.* += 1;
        },
        .update => {
            const source = fs.read(alloc, op.path) catch |err| {
                try diagnostic.report("Failed to read file to update {s}: {s}", .{ op.path, @errorName(err) });
                return err;
            };
            defer alloc.free(source);
            const contents = try updated(alloc, source, op, diagnostic);
            defer alloc.free(contents);
            const destination = if (moving) op.moved_to.? else op.path;
            try beforeMutation(fs, destination, diagnostic);
            if (moving) {
                fs.create(destination, contents) catch |err| {
                    try diagnostic.report("Failed to write file {s}: {s}", .{ destination, @errorName(err) });
                    return err;
                };
                // Record the created destination immediately. If removal or a
                // cancellation fails next, both the output and source survive.
                effects[completed.*] = .{ .kind = .add, .path = destination };
                completed.* += 1;
                try beforeMutation(fs, op.path, diagnostic);
                fs.remove(op.path) catch |err| {
                    try diagnostic.report("Failed to remove original {s}: {s}; destination '{s}' was created and original remains", .{ op.path, @errorName(err), destination });
                    return err;
                };
                effects[completed.* - 1].kind = .update;
            } else {
                fs.replace(destination, contents) catch |err| {
                    try diagnostic.report("Failed to write file {s}: {s}", .{ destination, @errorName(err) });
                    return err;
                };
                effects[completed.*] = .{ .kind = .update, .path = destination };
                completed.* += 1;
            }
        },
    }
}

const Replacement = struct { start: usize, old_len: usize, new: []const []const u8 };

fn updated(alloc: std.mem.Allocator, source: []const u8, op: Op, diagnostic: *Diagnostic) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(source)) {
        try diagnostic.report("Failed to update {s}: source is not valid UTF-8", .{op.path});
        return error.ApplyFailed;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, source, '\n');
    while (split.next()) |line| try lines.append(a, line);
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
    var replacements: std.ArrayListUnmanaged(Replacement) = .empty;
    var next: usize = 0;
    for (op.chunks) |chunk| {
        if (chunk.context) |context| if (context.len != 0) {
            const at = try matching.seek(alloc, lines.items, &.{context}, next, false) orelse {
                try diagnostic.report("Failed to find context '{s}' in {s}", .{ context, op.path });
                return error.ApplyFailed;
            };
            next = at + 1;
        };
        if (chunk.old.len == 0) {
            var at = if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) lines.items.len - 1 else lines.items.len;
            if (chunk.context != null and chunk.context.?.len != 0 and !chunk.eof) at = @min(next, lines.items.len);
            try replacements.append(a, .{ .start = at, .old_len = 0, .new = chunk.new });
            continue;
        }
        var pattern = chunk.old;
        var replacement = chunk.new;
        var found = try matching.seek(alloc, lines.items, pattern, next, chunk.eof);
        if (found == null and pattern[pattern.len - 1].len == 0) {
            pattern = pattern[0 .. pattern.len - 1];
            if (replacement.len > 0 and replacement[replacement.len - 1].len == 0) replacement = replacement[0 .. replacement.len - 1];
            found = try matching.seek(alloc, lines.items, pattern, next, chunk.eof);
        }
        const at = found orelse {
            const expected = try std.mem.join(a, "\n", chunk.old);
            try diagnostic.report("Failed to find expected lines in {s}:\n{s}", .{ op.path, expected });
            return error.ApplyFailed;
        };
        try replacements.append(a, .{ .start = at, .old_len = pattern.len, .new = replacement });
        next = at + pattern.len;
    }
    // Stable insertion sort preserves source chunk order for equal offsets.
    var n: usize = 1;
    while (n < replacements.items.len) : (n += 1) {
        const value = replacements.items[n];
        var j = n;
        while (j > 0 and replacements.items[j - 1].start > value.start) : (j -= 1) replacements.items[j] = replacements.items[j - 1];
        replacements.items[j] = value;
    }
    var reversed = replacements.items.len;
    while (reversed > 0) {
        reversed -= 1;
        const item = replacements.items[reversed];
        // Build each splice in arena storage; later chunks use original offsets.
        var next_lines: std.ArrayListUnmanaged([]const u8) = .empty;
        const start = @min(item.start, lines.items.len);
        const finish = @min(start + item.old_len, lines.items.len);
        try next_lines.appendSlice(a, lines.items[0..start]);
        try next_lines.appendSlice(a, item.new);
        try next_lines.appendSlice(a, lines.items[finish..]);
        lines = next_lines;
    }
    if (lines.items.len == 0 or lines.items[lines.items.len - 1].len != 0) try lines.append(a, "");
    return std.mem.join(alloc, "\n", lines.items);
}

const FakeFs = struct {
    alloc: std.mem.Allocator,
    files: std.StringHashMap([]u8),
    denied: ?[]const u8 = null,
    fail_path: ?[]const u8 = null,
    fail_remove_path: ?[]const u8 = null,
    mutations: usize = 0,
    checks: usize = 0,
    cancel_after: ?usize = null,

    fn init(alloc: std.mem.Allocator) FakeFs {
        return .{ .alloc = alloc, .files = .init(alloc) };
    }
    fn deinit(self: *FakeFs) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.files.deinit();
    }
    fn seed(self: *FakeFs, path: []const u8, text: []const u8) !void {
        const key = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(key);
        const value = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(value);
        try self.files.put(key, value);
    }
    pub fn validate(self: *FakeFs, path: []const u8, _: Action) !void {
        self.checks += 1;
        if (self.denied) |denied| if (std.mem.eql(u8, path, denied)) return error.AccessDenied;
    }
    pub fn samePath(_: *FakeFs, source: []const u8, destination: []const u8) !bool {
        const left = if (std.mem.startsWith(u8, source, "./")) source[2..] else source;
        const right = if (std.mem.startsWith(u8, destination, "./")) destination[2..] else destination;
        return std.mem.eql(u8, left, right);
    }
    pub fn checkCancelled(self: *FakeFs) !void {
        if (self.cancel_after) |n| if (self.mutations >= n) return error.Cancelled;
    }
    pub fn read(self: *FakeFs, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        return alloc.dupe(u8, self.files.get(path) orelse return error.FileNotFound);
    }
    pub fn create(self: *FakeFs, path: []const u8, text: []const u8) !void {
        if (self.files.contains(path)) return error.PathAlreadyExists;
        if (self.fail_path) |fail| if (std.mem.eql(u8, path, fail)) return error.TestWriteFailure;
        try self.seed(path, text);
        self.mutations += 1;
    }
    pub fn replace(self: *FakeFs, path: []const u8, text: []const u8) !void {
        const slot = self.files.getPtr(path) orelse return error.FileNotFound;
        const owned = try self.alloc.dupe(u8, text);
        self.alloc.free(slot.*);
        slot.* = owned;
        self.mutations += 1;
    }
    pub fn remove(self: *FakeFs, path: []const u8) !void {
        if (self.fail_remove_path) |fail| if (std.mem.eql(u8, path, fail)) return error.TestRemoveFailure;
        const old = self.files.fetchRemove(path) orelse return error.FileNotFound;
        self.alloc.free(old.key);
        self.alloc.free(old.value);
        self.mutations += 1;
    }
};

test "apply_patch ordered add update move delete and metadata" {
    const alloc = std.testing.allocator;
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    try fs.seed("old.txt", "start\n  hello old  \nend\n");
    try fs.seed("gone.txt", "gone\n");
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc,
        \\*** Begin Patch
        \\*** Add File: new.txt
        \\+new
        \\*** Update File: old.txt
        \\*** Move to: moved.txt
        \\@@ start
        \\-hello old
        \\+hello new
        \\ end
        \\*** Delete File: gone.txt
        \\*** End Patch
    , &diagnostic);
    defer patch.deinit();
    var output = try execute(&fs, alloc, &patch, &diagnostic);
    defer output.deinit();
    const actual = try std.fmt.allocPrint(alloc, "{s}{s}\nnew={s}moved={s}old={any} gone={any}", .{ output.text, output.details_json, fs.files.get("new.txt").?, fs.files.get("moved.txt").?, fs.files.contains("old.txt"), fs.files.contains("gone.txt") });
    defer alloc.free(actual);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Success. Updated the following files:
        \\A new.txt
        \\M moved.txt
        \\D gone.txt
        \\{"v":1,"parsed":{"ops":[{"type":"add","path":"new.txt"},{"type":"update","path":"old.txt","movedTo":"moved.txt"},{"type":"delete","path":"gone.txt"}],"deletedPaths":["gone.txt"]}}
        \\new=new
        \\moved=start
        \\hello new
        \\end
        \\old=false gone=false"
    ).expectEqual(actual);
}

test "apply_patch preflights a late denied destination before all mutation" {
    const alloc = std.testing.allocator;
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    fs.denied = "../outside.txt";
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, "*** Begin Patch\n*** Add File: safe.txt\n+first\n*** Add File: ../outside.txt\n+denied\n*** End Patch", &diagnostic);
    defer patch.deinit();
    try std.testing.expectError(error.AccessDenied, execute(&fs, alloc, &patch, &diagnostic));
    try std.testing.expectEqual(@as(usize, 0), fs.mutations);
    try std.testing.expect(!fs.files.contains("safe.txt"));
}

test "apply_patch late failure and cancellation identify completed effects" {
    const alloc = std.testing.allocator;
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    fs.fail_path = "second.txt";
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, "*** Begin Patch\n*** Add File: first.txt\n+first\n*** Add File: second.txt\n+second\n*** End Patch", &diagnostic);
    defer patch.deinit();
    try std.testing.expectError(error.TestWriteFailure, execute(&fs, alloc, &patch, &diagnostic));
    try std.testing.expectEqualStrings("first\n", fs.files.get("first.txt").?);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message.?, "A first.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message.?, "second.txt") != null);
    var cancelled = FakeFs.init(alloc);
    defer cancelled.deinit();
    cancelled.cancel_after = 1;
    try std.testing.expectError(error.Cancelled, execute(&cancelled, alloc, &patch, &diagnostic));
    try std.testing.expectEqualStrings("first\n", cancelled.files.get("first.txt").?);
    try std.testing.expect(!cancelled.files.contains("second.txt"));
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message.?, "A first.txt") != null);
}

fn expectFiles(fs: *const FakeFs, expected: std.json.Value) !void {
    try std.testing.expectEqual(expected.object.count(), fs.files.count());
    var it = expected.object.iterator();
    while (it.next()) |entry| try std.testing.expectEqualStrings(entry.value_ptr.string, fs.files.get(entry.key_ptr.*) orelse return error.MissingFixtureFile);
}

test "apply_patch installed reference 60 grammar matching metadata and error fixtures" {
    const alloc = std.testing.allocator;
    const fixtures = try std.json.parseFromSlice(std.json.Value, alloc, @embedFile("patch/reference.json"), .{});
    defer fixtures.deinit();
    for (fixtures.value.object.get("cases").?.array.items) |fixture| {
        const name = fixture.object.get("name").?.string;
        errdefer std.debug.print("apply_patch reference fixture: {s}\n", .{name});
        var fs = FakeFs.init(alloc);
        defer fs.deinit();
        var initial = fixture.object.get("files").?.object.iterator();
        while (initial.next()) |entry| try fs.seed(entry.key_ptr.*, entry.value_ptr.string);
        var diagnostic = Diagnostic.init(alloc);
        defer diagnostic.deinit();
        const result = fixture.object.get("result").?.object;
        const successful = result.get("exitCode").?.integer == 0;
        const os_error = fixture.object.get("os_error").?.bool;
        var patch = parse(alloc, fixture.object.get("patch").?.string, &diagnostic) catch |err| {
            if (successful) return err;
            try std.testing.expectError(error.InvalidPatch, @as(anyerror!void, err));
            try std.testing.expectEqualStrings(matching.trim(result.get("stderr").?.string), diagnostic.message.?);
            try expectFiles(&fs, fixture.object.get("final").?);
            continue;
        };
        defer patch.deinit();
        var output = execute(&fs, alloc, &patch, &diagnostic) catch |err| {
            if (successful) return err;
            if (os_error) {
                const classes = [_]struct { marker: []const u8, expected: anyerror }{
                    .{ .marker = "EEXIST", .expected = error.PathAlreadyExists },
                    .{ .marker = "ENOENT", .expected = error.FileNotFound },
                };
                var checked = false;
                for (classes) |class| {
                    if (std.mem.indexOf(u8, result.get("stderr").?.string, class.marker) != null) {
                        try std.testing.expectError(class.expected, @as(anyerror!void, err));
                        checked = true;
                        break;
                    }
                }
                try std.testing.expect(checked);
            } else try std.testing.expectEqualStrings(matching.trim(result.get("stderr").?.string), diagnostic.message.?);
            try expectFiles(&fs, fixture.object.get("final").?);
            continue;
        };
        defer output.deinit();
        try std.testing.expect(successful);
        try std.testing.expectEqualStrings(result.get("stdout").?.string, output.text);
        const details = try std.json.Stringify.valueAlloc(alloc, fixture.object.get("details").?, .{});
        defer alloc.free(details);
        try std.testing.expectEqualStrings(details, output.details_json);
        try expectFiles(&fs, fixture.object.get("final").?);
    }
}

test "apply_patch existing targets and denied alias destination preserve both files" {
    const alloc = std.testing.allocator;
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, "*** Begin Patch\n*** Update File: source.txt\n*** Move to: dest.txt\n@@\n-old\n+new\n*** End Patch", &diagnostic);
    defer patch.deinit();
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    try fs.seed("source.txt", "old\n");
    try fs.seed("dest.txt", "keep\n");
    try std.testing.expectError(error.PathAlreadyExists, execute(&fs, alloc, &patch, &diagnostic));
    try std.testing.expectEqual(@as(usize, 0), fs.mutations);
    try std.testing.expectEqualStrings("old\n", fs.files.get("source.txt").?);
    try std.testing.expectEqualStrings("keep\n", fs.files.get("dest.txt").?);
    var alias = try parse(alloc, "*** Begin Patch\n*** Update File: source.txt\n*** Move to: ./source.txt\n@@\n-old\n+new\n*** End Patch", &diagnostic);
    defer alias.deinit();
    fs.denied = "./source.txt";
    try std.testing.expectError(error.AccessDenied, execute(&fs, alloc, &alias, &diagnostic));
    try std.testing.expectEqual(@as(usize, 0), fs.mutations);
    try std.testing.expectEqualStrings("old\n", fs.files.get("source.txt").?);
}

test "apply_patch cancellation during a move reports destination creation and retained source" {
    const alloc = std.testing.allocator;
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, "*** Begin Patch\n*** Update File: source.txt\n*** Move to: dest.txt\n@@\n-old\n+new\n*** End Patch", &diagnostic);
    defer patch.deinit();
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    try fs.seed("source.txt", "old\n");
    fs.cancel_after = 1;
    try std.testing.expectError(error.Cancelled, execute(&fs, alloc, &patch, &diagnostic));
    const actual = try std.fmt.allocPrint(alloc, "{s}\nsource={s}dest={s}", .{ diagnostic.message.?, fs.files.get("source.txt").?, fs.files.get("dest.txt").? });
    defer alloc.free(actual);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Patch cancelled before modifying 'source.txt': Cancelled
        \\Completed filesystem effects before failure:
        \\A dest.txt
        \\
        \\source=old
        \\dest=new
        \\"
    ).expectEqual(actual);
}

test "apply_patch move source-removal failure reports both surviving files" {
    const alloc = std.testing.allocator;
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, "*** Begin Patch\n*** Update File: source.txt\n*** Move to: dest.txt\n@@\n-old\n+new\n*** End Patch", &diagnostic);
    defer patch.deinit();
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    try fs.seed("source.txt", "old\n");
    fs.fail_remove_path = "source.txt";
    try std.testing.expectError(error.TestRemoveFailure, execute(&fs, alloc, &patch, &diagnostic));
    const actual = try std.fmt.allocPrint(alloc, "{s}\nsource={s}dest={s}", .{ diagnostic.message.?, fs.files.get("source.txt").?, fs.files.get("dest.txt").? });
    defer alloc.free(actual);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Failed to remove original source.txt: TestRemoveFailure; destination 'dest.txt' was created and original remains
        \\Completed filesystem effects before failure:
        \\A dest.txt
        \\
        \\source=old
        \\dest=new
        \\"
    ).expectEqual(actual);
}

test "apply_patch preaborted cancellation precedes path validation and mutation" {
    const alloc = std.testing.allocator;
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, "*** Begin Patch\n*** Add File: first.txt\n+first\n*** End Patch", &diagnostic);
    defer patch.deinit();
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    fs.cancel_after = 0;
    try std.testing.expectError(error.Cancelled, execute(&fs, alloc, &patch, &diagnostic));
    try std.testing.expectEqual(@as(usize, 0), fs.checks);
    try std.testing.expectEqual(@as(usize, 0), fs.mutations);
    try std.testing.expectEqual(@as(usize, 0), fs.files.count());
}

test "apply_patch parse and execution allocation failures retain ownership and effects" {
    const alloc = std.testing.allocator;
    const input = "*** Begin Patch\n*** Add File: first.txt\n+first\n*** Update File: source.txt\n@@\n-const value = 11;\n+const value = 12;\n*** End Patch";
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn run(failing: std.mem.Allocator, text: []const u8) !void {
            var diagnostic = Diagnostic.init(failing);
            defer diagnostic.deinit();
            var patch = try parse(failing, text, &diagnostic);
            defer patch.deinit();
        }
    }.run, .{input});
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, input, &diagnostic);
    defer patch.deinit();
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn run(failing: std.mem.Allocator, parsed: *const Patch) !void {
            var fs = FakeFs.init(std.testing.allocator);
            defer fs.deinit();
            try fs.seed("source.txt", "const value = 10;\n");
            var detail = Diagnostic.init(failing);
            defer detail.deinit();
            var output = execute(&fs, failing, parsed, &detail) catch |err| {
                if (fs.files.contains("first.txt")) {
                    try std.testing.expect(detail.message != null);
                    try std.testing.expect(std.mem.indexOf(u8, detail.message.?, "A first.txt") != null);
                }
                return err;
            };
            defer output.deinit();
        }
    }.run, .{&patch});
}

test "apply_patch diagnostics can grow when reused after a smaller reserved execution" {
    const alloc = std.testing.allocator;
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    var patch = try parse(alloc, "*** Begin Patch\n*** Add File: f.txt\n+first\n*** End Patch", &diagnostic);
    defer patch.deinit();
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    var output = try execute(&fs, alloc, &patch, &diagnostic);
    defer output.deinit();
    const bad_line = try alloc.alloc(u8, 8192);
    defer alloc.free(bad_line);
    @memset(bad_line, 'x');
    const bad_patch = try std.fmt.allocPrint(alloc, "*** Begin Patch\n{s}\n*** End Patch", .{bad_line});
    defer alloc.free(bad_patch);
    try std.testing.expectError(error.InvalidPatch, parse(alloc, bad_patch, &diagnostic));
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message.?, bad_line) != null);
}

test "apply_patch final metadata arena growth retains every allocation owner" {
    const alloc = std.testing.allocator;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "*** Begin Patch\n");
    for (0..64) |i| {
        const hunk = try std.fmt.allocPrint(alloc, "*** Add File: path-{d}.txt\n+line\n", .{i});
        defer alloc.free(hunk);
        try text.appendSlice(alloc, hunk);
    }
    try text.appendSlice(alloc, "*** End Patch");
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn run(failing: std.mem.Allocator, input: []const u8) !void {
            var diagnostic = Diagnostic.init(failing);
            defer diagnostic.deinit();
            var patch = try parse(failing, input, &diagnostic);
            defer patch.deinit();
            try std.testing.expectEqual(@as(usize, 64), patch.ops.len);
            try std.testing.expectEqualStrings("path-0.txt", patch.ops[0].path);
            try std.testing.expectEqualStrings("path-63.txt", patch.ops[63].path);
            try std.testing.expect(std.mem.indexOf(u8, patch.details_json, "path-63.txt") != null);
        }
    }.run, .{text.items});
}

test "apply_patch rejects invalid UTF-8 input and source without changing bytes" {
    const alloc = std.testing.allocator;
    var diagnostic = Diagnostic.init(alloc);
    defer diagnostic.deinit();
    try std.testing.expectError(error.InvalidPatch, parse(alloc, "*** Begin Patch\n\xff\n*** End Patch", &diagnostic));
    var patch = try parse(alloc, "*** Begin Patch\n*** Update File: f.txt\n@@\n-old\n+new\n*** End Patch", &diagnostic);
    defer patch.deinit();
    var fs = FakeFs.init(alloc);
    defer fs.deinit();
    try fs.seed("f.txt", "\xffold\n");
    try std.testing.expectError(error.ApplyFailed, execute(&fs, alloc, &patch, &diagnostic));
    try std.testing.expectEqualStrings("\xffold\n", fs.files.get("f.txt").?);
    try std.testing.expectEqual(@as(usize, 0), fs.mutations);
}

test "apply_patch fuzz parser owns or rejects arbitrary input" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var diagnostic = Diagnostic.init(std.testing.allocator);
            defer diagnostic.deinit();
            var patch = parse(std.testing.allocator, smith.in orelse "", &diagnostic) catch |err| switch (err) {
                error.InvalidPatch => {
                    try std.testing.expect(diagnostic.message != null);
                    return;
                },
                else => return err,
            };
            defer patch.deinit();
        }
    }.run, .{ .corpus = &.{ "", "*** Begin Patch\n*** End Patch", "*** Begin Patch\n*** Add File: f.txt\n+line\n*** End Patch", "*** Begin Patch\n*** Update File: f.txt\n@@\n-old\n+new\n*** End Patch", "\xff\xfe\x00" } });
}

test "apply_patch property literal add content round trips" {
    try (@import("zcheck")).check(struct {
        const Args = struct { bytes: [24]u8 };

        fn prop(args: Args) bool {
            return run(args) catch |err| {
                std.debug.print("apply_patch literal round-trip property error: {s}\n", .{@errorName(err)});
                return false;
            };
        }

        fn run(args: Args) !bool {
            const alloc = std.testing.allocator;
            var text: [24]u8 = undefined;
            for (args.bytes, 0..) |byte, i| text[i] = 'a' + byte % 26;
            const input = try std.fmt.allocPrint(alloc, "*** Begin Patch\n*** Add File: f.txt\n+{s}\n*** End Patch", .{text});
            defer alloc.free(input);
            var diagnostic = Diagnostic.init(alloc);
            defer diagnostic.deinit();
            var patch = try parse(alloc, input, &diagnostic);
            defer patch.deinit();
            var fs = FakeFs.init(alloc);
            defer fs.deinit();
            var output = try execute(&fs, alloc, &patch, &diagnostic);
            defer output.deinit();
            const saved = fs.files.get("f.txt").?;
            return saved.len == text.len + 1 and std.mem.eql(u8, saved[0..text.len], &text) and saved[text.len] == '\n';
        }
    }.prop, .{ .iterations = 100 });
}
