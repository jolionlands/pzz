//! Authoritative PDF cross-reference sections and source-ordered recovery.
//! Source behavior: PDFjs XRef.readXRef/readXRefTable/readXRefStream and
//! fetchCompressed in unpdf1.6.2/PDFjs5.6.205 at immutable
//! ada343803945d977b9a1be8e72184b0422f8e5d1:
//! https://github.com/mozilla/pdf.js/blob/ada343803945d977b9a1be8e72184b0422f8e5d1/src/core/xref.js
//! A compressed member is current only when its stream id and index match xref.
const std = @import("std");
const syntax = @import("web_access_pdf_parse.zig");
const filters = @import("web_access_pdf_stream.zig");
const Allocator = std.mem.Allocator;
const Error = syntax.Error;
const Parser = syntax.Parser;
const Value = syntax.Value;
const max_objects: usize = 100_000;
const max_decoded_bytes: usize = 128 * 1024 * 1024;

pub const Entry = union(enum) {
    free,
    plain: struct { offset: usize, generation: u16 },
    compressed: struct { stream: u32, index: usize },
};
pub const Index = struct {
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    trailer: Value = .null,
    decoded_bytes: usize = 0,
    encrypted: bool = false,
    repaired: bool = false,
    physical: ?Physical = null,
    recovery_trailers: []const Value = &.{},
    top_dict: Value = .null,
    decoded_sections: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
};
pub const Object = struct {
    id: u32,
    generation: u16,
    value: Value,
    stream: ?[]const u8 = null,
    offset: usize = 0,
    end: usize = 0,
};

/// Parse only the object at the selected offset, never a later same-id object.
pub fn objectAt(alloc: Allocator, bytes: []const u8, offset: usize) Error!Object {
    if (offset >= bytes.len) return error.InvalidPdf;
    var p: Parser = .{ .alloc = alloc, .data = bytes, .pos = offset };
    const id = try number(u32, try p.next());
    const generation = try number(u16, try p.next());
    if (!word(try p.next(), "obj")) return error.InvalidPdf;
    const value = try p.value(0);
    var out: Object = .{ .id = id, .generation = generation, .value = value, .offset = offset };
    var end = try p.next();
    if (word(end, "stream")) {
        if (value != .dict) return error.InvalidPdf;
        if (p.pos < bytes.len and bytes[p.pos] == '\r') p.pos += 1;
        if (p.pos < bytes.len and bytes[p.pos] == '\n') p.pos += 1 else if (p.pos == 0 or bytes[p.pos - 1] != '\r') return error.InvalidPdf;
        const start = p.pos;
        if (value.get("Length")) |length| if (length.integer()) |n| {
            if (n > bytes.len - start) return error.InvalidPdf;
            out.stream = bytes[start..][0..n];
            p.pos += n;
            if (!word(try p.next(), "endstream")) return error.InvalidPdf;
        };
        if (out.stream == null) {
            // Preserve indirect-Length handling; Pdf.stream checks its resolved
            // value once all selected objects have been loaded.
            const at = std.mem.indexOfPos(u8, bytes, start, "endstream") orelse return error.InvalidPdf;
            out.stream = bytes[start..at];
            p.pos = at + "endstream".len;
        }
        end = try p.next();
    }
    if (!word(end, "endobj")) return error.InvalidPdf;
    out.end = p.pos;
    return out;
}

pub fn load(alloc: Allocator, bytes: []const u8, decoded_limit: usize) Error!Index {
    var state: State = .{ .alloc = alloc, .bytes = bytes, .decoded_limit = @min(decoded_limit, max_decoded_bytes) };
    const marker = std.mem.lastIndexOf(u8, bytes, "startxref") orelse {
        try state.recover();
        return state.result();
    };
    var tail: Parser = .{ .alloc = alloc, .data = bytes, .pos = marker + "startxref".len };
    const first = number(usize, try tail.next()) catch |err| switch (err) {
        error.InvalidPdf => {
            try state.recover();
            return state.result();
        },
        else => return err,
    };
    try state.queue.append(alloc, first);
    var at: usize = 0;
    while (at < state.queue.items.len) : (at += 1) {
        const offset = state.queue.items[at];
        if (state.visited.contains(offset)) continue;
        if (state.visited.count() == 1000) return error.PdfLimit;
        try state.visited.put(alloc, offset, {});
        const trailer = state.section(offset) catch |err| switch (err) {
            // readXRef retains an already valid topDict when an older section
            // fails. A full rebuild is needed only when no topDict was read.
            error.InvalidPdf => continue,
            else => return err,
        };
        state.noteTrailer(trailer);
        // Hybrid stream supplements this section before walking older updates.
        const hybrid = state.fieldValue(trailer.get("XRefStm") orelse .null) catch |err| switch (err) {
            error.InvalidPdf => continue,
            else => return err,
        };
        if (hybrid.integer()) |n| try state.queue.append(alloc, n);
        const prev = state.fieldValue(trailer.get("Prev") orelse .null) catch |err| switch (err) {
            error.InvalidPdf => continue,
            else => return err,
        };
        if (prev == .ref) try state.queue.append(alloc, prev.ref.id) else if (prev.integer()) |n| try state.queue.append(alloc, n);
    }
    if (state.index.trailer == .null) try state.recover();
    return state.result();
}

/// Root/Pages validation may request indexObjects after a normal xref read.
/// Carry both the charged work and decoded xref buffers across that restart.
pub fn rebuild(alloc: Allocator, bytes: []const u8, previous: Index, decoded_limit: usize) Error!Index {
    var state: State = .{
        .alloc = alloc,
        .bytes = bytes,
        .index = previous,
        .decoded_limit = @min(decoded_limit, max_decoded_bytes),
        .decoded_bytes = previous.decoded_bytes,
        .decoded_sections = previous.decoded_sections,
    };
    try state.recover();
    return state.result();
}

/// A syntax-only repair catalogue. Streams are skipped by their parsed bounds;
/// scanning never decodes them or grants a second decompression allowance.
pub const Physical = struct {
    by_id: std.AutoHashMapUnmanaged(u32, Object) = .empty,
    by_ref: std.AutoHashMapUnmanaged(u64, Object) = .empty,
    // indexObjects: later same-generation definitions replace earlier ones;
    // another generation does not displace the first physical generation.
    recovery_plain: std.AutoHashMapUnmanaged(u32, Object) = .empty,
    sections: std.ArrayList(usize) = .empty,
    trailers: std.ArrayList(Value) = .empty,

    pub fn find(self: *const Physical, id: u32, generation: u16) ?Object {
        return self.by_ref.get(refKey(id, generation)) orelse self.by_id.get(id);
    }
};
fn refKey(id: u32, generation: u16) u64 {
    return (@as(u64, generation) << 32) | id;
}
pub fn scan(alloc: Allocator, bytes: []const u8) Error!Physical {
    var out: Physical = .{};
    var p: Parser = .{ .alloc = alloc, .data = bytes };
    var object_count: usize = 0;
    while (true) {
        p.space();
        const start = p.pos;
        const first = p.next() catch |err| switch (err) {
            error.InvalidPdf => continue,
            else => return err,
        };
        if (first.kind == .eof) break;
        if (word(first, "xref")) continue;
        if (word(first, "trailer")) {
            const value = p.value(0) catch |err| switch (err) {
                error.InvalidPdf => continue,
                else => return err,
            };
            if (value == .dict) {
                if (out.trailers.items.len == 1000) return error.PdfLimit;
                try out.trailers.append(alloc, value);
            }
            continue;
        }
        if (first.kind != .number) continue;
        const after_first = p.pos;
        const second = p.next() catch |err| switch (err) {
            error.InvalidPdf => continue,
            else => return err,
        };
        const third = p.next() catch |err| switch (err) {
            error.InvalidPdf => continue,
            else => return err,
        };
        if (second.kind != .number or !word(third, "obj")) {
            p.pos = after_first;
            continue;
        }
        const object = objectAt(alloc, bytes, start) catch |err| switch (err) {
            error.InvalidPdf => {
                p.pos = after_first;
                continue;
            },
            else => return err,
        };
        p.pos = object.end;
        object_count += 1;
        if (object_count > max_objects) return error.PdfLimit;
        try out.by_id.put(alloc, object.id, object);
        try out.by_ref.put(alloc, refKey(object.id, object.generation), object);
        if (out.recovery_plain.get(object.id)) |old| {
            if (old.generation == object.generation) try out.recovery_plain.put(alloc, object.id, object);
        } else try out.recovery_plain.put(alloc, object.id, object);
        if ((object.value.get("Type") orelse @as(Value, .null)).named("XRef")) {
            if (out.sections.items.len == 1000) return error.PdfLimit;
            try out.sections.append(alloc, start);
        }
    }
    return out;
}

const State = struct {
    alloc: Allocator,
    bytes: []const u8,
    index: Index = .{},
    visited: std.AutoHashMapUnmanaged(usize, void) = .empty,
    queue: std.ArrayList(usize) = .empty,
    decoded_bytes: usize = 0,
    decoded_limit: usize,
    // A failed section may have already decoded its stream before detecting a
    // bad W/Index. Replaying that section in recovery reuses the exact buffer.
    decoded_sections: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,

    fn result(self: *State) Index {
        self.index.decoded_bytes = self.decoded_bytes;
        self.index.decoded_sections = self.decoded_sections;
        return self.index;
    }

    fn noteTrailer(self: *State, trailer: Value) void {
        if (self.index.trailer != .null) return;
        self.index.trailer = trailer;
        self.index.encrypted = if (trailer.get("Encrypt")) |v| v != .null else false;
    }

    fn recover(self: *State) Error!void {
        const physical = try scan(self.alloc, self.bytes);
        self.index.physical = physical;
        self.index.repaired = true;
        self.index.top_dict = self.index.trailer;
        self.index.trailer = .null;
        self.index.encrypted = false;
        self.index.recovery_trailers = physical.trailers.items;
        self.index.entries.clearRetainingCapacity();
        // xref.js indexObjects clears the old entries, indexes physical objects
        // first, then reads xref streams in ascending physical order. Stream
        // entries fill empty slots only; they never replace physical objects.
        var it = physical.recovery_plain.iterator();
        while (it.next()) |entry| try self.put(entry.key_ptr.*, .{ .plain = .{
            .offset = entry.value_ptr.offset,
            .generation = entry.value_ptr.generation,
        } });
        var replayed: std.AutoHashMapUnmanaged(usize, void) = .empty;
        for (physical.sections.items) |first| {
            var queue: std.ArrayList(usize) = .empty;
            try queue.append(self.alloc, first);
            var at: usize = 0;
            while (at < queue.items.len) : (at += 1) {
                const offset = queue.items[at];
                if (replayed.contains(offset)) continue;
                if (replayed.count() == 1000) return error.PdfLimit;
                try replayed.put(self.alloc, offset, {});
                const trailer = self.section(offset) catch |err| switch (err) {
                    error.InvalidPdf => continue,
                    else => return err,
                };
                if (self.index.top_dict == .null) self.index.top_dict = trailer;
                const hybrid = self.fieldValue(trailer.get("XRefStm") orelse .null) catch |err| switch (err) {
                    error.InvalidPdf => continue,
                    else => return err,
                };
                if (hybrid.integer()) |n| try queue.append(self.alloc, n);
                const prev = self.fieldValue(trailer.get("Prev") orelse .null) catch |err| switch (err) {
                    error.InvalidPdf => continue,
                    else => return err,
                };
                if (prev == .ref) try queue.append(self.alloc, prev.ref.id) else if (prev.integer()) |n| try queue.append(self.alloc, n);
            }
        }
    }

    fn put(self: *State, id: u32, entry: Entry) Error!void {
        // The queue starts at the latest startxref: older entries never win,
        // including free entries that invalidate an older live definition.
        if (self.index.entries.contains(id)) return;
        if (self.index.entries.count() == max_objects) return error.PdfLimit;
        try self.index.entries.put(self.alloc, id, entry);
    }

    fn section(self: *State, offset: usize) Error!Value {
        if (offset >= self.bytes.len) return error.InvalidPdf;
        var p: Parser = .{ .alloc = self.alloc, .data = self.bytes, .pos = offset };
        const first = try p.next();
        if (!word(first, "xref")) return self.streamSection(offset);
        while (true) {
            const start = try p.next();
            if (word(start, "trailer")) {
                const trailer = try p.value(0);
                if (trailer != .dict) return error.InvalidPdf;
                return trailer;
            }
            const id = try number(u32, start);
            const count = try number(usize, try p.next());
            if (count > max_objects or count > std.math.maxInt(u32) - id) return error.PdfLimit;
            for (0..count) |i| {
                const address = try number(usize, try p.next());
                const generation = try number(u16, try p.next());
                const kind = try p.next();
                const entry: Entry = if (word(kind, "f")) .free else if (word(kind, "n")) .{ .plain = .{ .offset = address, .generation = generation } } else return error.InvalidPdf;
                try self.put(id + @as(u32, @intCast(i)), entry);
            }
        }
    }

    fn decodedObject(self: *State, object: Object) Error![]const u8 {
        const offset = object.offset;
        const dict = object.value;
        var data = self.decoded_sections.get(offset) orelse object.stream orelse return error.InvalidPdf;
        if (!self.decoded_sections.contains(offset)) {
            if (dict.get("Filter")) |filter| {
                const list = if (filter == .array) filter.array else &[_]Value{filter};
                const params = dict.get("DecodeParms") orelse .null;
                for (list, 0..) |f, i| {
                    if (f != .name) return error.InvalidPdf;
                    const opt = if (params == .array and i < params.array.len) params.array[i] else if (params == .dict) params else .null;
                    data = try filters.decode(self.alloc, f.name, data, opt, self.decoded_limit - self.decoded_bytes);
                    self.decoded_bytes += data.len;
                }
            }
            try self.decoded_sections.put(self.alloc, offset, data);
        }
        return data;
    }
    // Dict.get performs exactly one dereference before readXRef inspects Prev
    // or XRefStm. In particular, a missing reference yields null, not its id.
    fn fieldValue(self: *State, value: Value) Error!Value {
        if (value != .ref) return value;
        const selected = self.index.entries.get(value.ref.id) orelse return .null;
        switch (selected) {
            .free => return .null,
            .plain => |plain| {
                if (plain.generation != value.ref.generation) return error.InvalidPdf;
                const object = try objectAt(self.alloc, self.bytes, plain.offset);
                if (object.id != value.ref.id or object.generation != plain.generation) return error.InvalidPdf;
                return object.value;
            },
            .compressed => |compressed| {
                const owner_entry = self.index.entries.get(compressed.stream) orelse return error.InvalidPdf;
                if (owner_entry != .plain or owner_entry.plain.generation != 0) return error.InvalidPdf;
                const owner = try objectAt(self.alloc, self.bytes, owner_entry.plain.offset);
                if (owner.id != compressed.stream or owner.generation != 0) return error.InvalidPdf;
                const n = (owner.value.get("N") orelse return error.InvalidPdf).integer() orelse return error.InvalidPdf;
                const first = (owner.value.get("First") orelse return error.InvalidPdf).integer() orelse return error.InvalidPdf;
                if (n > max_objects) return error.PdfLimit;
                const data = try self.decodedObject(owner);
                if (first > data.len) return error.InvalidPdf;
                var header: Parser = .{ .alloc = self.alloc, .data = data[0..first] };
                var found: ?usize = null;
                var end: ?usize = null;
                var previous: ?usize = null;
                for (0..n) |_| {
                    const id = try number(u32, try header.next());
                    const at = try number(usize, try header.next());
                    if (at > data.len - first or (previous != null and at <= previous.?)) return error.InvalidPdf;
                    previous = at;
                    if (found != null and end == null) end = at;
                    if (id == value.ref.id) {
                        found = at;
                        end = null;
                    }
                }
                if ((try header.next()).kind != .eof) return error.InvalidPdf;
                var parser: Parser = .{ .alloc = self.alloc, .data = data[first + (found orelse return error.InvalidPdf) .. first + (end orelse data.len - first)] };
                return parser.value(0);
            },
        }
    }
    fn streamSection(self: *State, offset: usize) Error!Value {
        const object = try objectAt(self.alloc, self.bytes, offset);
        const dict = object.value;
        if (!(dict.get("Type") orelse return error.InvalidPdf).named("XRef")) return error.InvalidPdf;
        const data = try self.decodedObject(object);
        const widths = dict.get("W") orelse return error.InvalidPdf;
        if (widths != .array or widths.array.len != 3) return error.InvalidPdf;
        var w: [3]usize = undefined;
        var row_size: usize = 0;
        for (&w, widths.array) |*dst, v| {
            dst.* = v.integer() orelse return error.InvalidPdf;
            if (dst.* > 8) return error.PdfLimit;
            row_size += dst.*;
        }
        if (row_size == 0) return error.InvalidPdf;
        const size = (dict.get("Size") orelse return error.InvalidPdf).integer() orelse return error.InvalidPdf;
        const defaults = [_]Value{ .{ .number = 0 }, .{ .number = @floatFromInt(size) } };
        const ranges: Value = dict.get("Index") orelse .{ .array = &defaults };
        if (ranges != .array or ranges.array.len % 2 != 0) return error.InvalidPdf;
        var cursor: usize = 0;
        var pair: usize = 0;
        while (pair < ranges.array.len) : (pair += 2) {
            const start = ranges.array[pair].integer() orelse return error.InvalidPdf;
            const count = ranges.array[pair + 1].integer() orelse return error.InvalidPdf;
            if (count > max_objects or start > std.math.maxInt(u32) or count > std.math.maxInt(u32) - start) return error.PdfLimit;
            if (start > size or count > size - start) return error.InvalidPdf;
            if (count > (data.len - cursor) / row_size) return error.InvalidPdf;
            for (0..count) |i| {
                const kind = if (w[0] == 0) 1 else field(data, &cursor, w[0]);
                const address = field(data, &cursor, w[1]);
                const third = field(data, &cursor, w[2]);
                const entry: Entry = switch (kind) {
                    0 => .free,
                    1 => .{ .plain = .{
                        .offset = std.math.cast(usize, address) orelse return error.PdfLimit,
                        .generation = std.math.cast(u16, third) orelse return error.InvalidPdf,
                    } },
                    2 => .{ .compressed = .{
                        .stream = std.math.cast(u32, address) orelse return error.InvalidPdf,
                        .index = std.math.cast(usize, third) orelse return error.PdfLimit,
                    } },
                    else => return error.InvalidPdf,
                };
                try self.put(@intCast(start + i), entry);
            }
        }
        return dict;
    }
};

fn field(bytes: []const u8, cursor: *usize, width: usize) u64 {
    var n: u64 = 0;
    for (bytes[cursor.*..][0..width]) |b| n = (n << 8) | b;
    cursor.* += width;
    return n;
}
fn number(comptime T: type, token: syntax.Token) Error!T {
    if (token.kind != .number) return error.InvalidPdf;
    return std.fmt.parseInt(T, token.bytes, 10) catch return error.InvalidPdf;
}
fn word(token: syntax.Token, expected: []const u8) bool {
    return token.kind == .word and std.mem.eql(u8, token.bytes, expected);
}
