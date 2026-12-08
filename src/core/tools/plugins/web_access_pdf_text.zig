//! Local PDF text extraction. Walk the page tree, resolve inherited resources,
//! decode compressed/object streams, text fonts and Info metadata. All storage
//! belongs to the caller's arena. Unsupported data returns an explicit failure.
const std = @import("std");
const syntax = @import("web_access_pdf_parse.zig");
const filters = @import("web_access_pdf_stream.zig");
const fonts = @import("web_access_pdf_font.zig");
const layout = @import("web_access_pdf_layout.zig");
const credential = @import("web_access_credential.zig");
const xref = @import("web_access_pdf_xref.zig");
const Allocator = std.mem.Allocator;
const Error = syntax.Error;
const Value = syntax.Value;
const Parser = syntax.Parser;
pub const Page = struct { num: usize, text: []const u8 };
pub const Result = union(enum) { pages: []const Page, failed: []const u8 };
pub const Document = struct { pages: []const Page, num_pages: usize, title: ?[]const u8, author: ?[]const u8 };
pub const Outcome = union(enum) { document: Document, failed: []const u8 };
const max_decoded_bytes: usize = 128 * 1024 * 1024;
const Object = struct { value: Value, generation: u16 = 0, stream: ?[]const u8 = null, decoded: ?[]const u8 = null, offset: usize = 0 };

const Pdf = struct {
    alloc: Allocator,
    objects: std.AutoHashMapUnmanaged(u32, Object) = .empty,
    trailer: Value = .null,
    decoded_bytes: usize = 0,
    decoded_limit: usize = max_decoded_bytes,
    pages: std.ArrayList(Page) = .empty,
    page_count: usize = 0,
    path: std.AutoHashMapUnmanaged(u32, void) = .empty,
    max_pages: usize,
    generation_fallback: bool = false,
    bad_plain: std.AutoHashMapUnmanaged(u32, void) = .empty,
    validation_broken: bool = false,

    fn resolve(self: *Pdf, v: Value) Error!Value {
        var current = v;
        for (0..100) |_| {
            if (current != .ref) return current;
            const object = self.objects.get(current.ref.id) orelse {
                if (self.bad_plain.contains(current.ref.id)) self.validation_broken = true;
                return error.InvalidPdf;
            };
            if (object.generation != current.ref.generation and
                !(self.generation_fallback and object.generation < current.ref.generation))
            {
                self.validation_broken = true;
                return error.InvalidPdf;
            }
            current = object.value;
        }
        return error.PdfLimit;
    }
    fn get(self: *Pdf, v: Value, name: []const u8) Error!?Value {
        return (try self.resolve(v)).get(name);
    }
    fn load(self: *Pdf, bytes: []const u8) Error!void {
        if (bytes.len < 8 or std.mem.indexOf(u8, bytes[0..@min(bytes.len, 1024)], "%PDF-") == null) return error.InvalidPdf;
        var index = try xref.load(self.alloc, bytes, self.decoded_limit);
        while (true) {
            self.objects.clearRetainingCapacity();
            self.bad_plain.clearRetainingCapacity();
            try self.loadSelected(bytes, &index);
            if (index.repaired) {
                self.trailer = try self.recoveryTrailer(&index);
                if (self.trailer.get("Encrypt")) |v| if (v != .null) return error.EncryptedPdf;
                return;
            }
            const valid_root = self.trailerPagesValid(self.trailer) catch |err| switch (err) {
                error.InvalidPdf => null,
                else => return err,
            };
            if (valid_root != null) {
                const root = try self.resolve(self.trailer.get("Root").?);
                const pages = root.get("Pages").?;
                self.validation_broken = false;
                var broken_page = false;
                _ = self.pageDictAt(pages, 0) catch |err| switch (err) {
                    error.InvalidPdf => blk: {
                        broken_page = self.validation_broken;
                        break :blk @as(Value, .null);
                    },
                    else => return err,
                };
                if (!broken_page) {
                    const count = try self.resolve((try self.resolve(pages)).get("Count") orelse @as(Value, .null));
                    if (count.integer()) |n| if (n > 1) {
                        _ = self.pageDictAt(pages, n - 1) catch |err| switch (err) {
                            error.InvalidPdf => blk: {
                                broken_page = self.validation_broken;
                                break :blk @as(Value, .null);
                            },
                            else => return err,
                        };
                    };
                }
                if (!broken_page) return;
            }
            // Carry already-decoded ObjStm buffers as well as xref buffers.
            // A rebuild selecting the same stream must not decode it twice.
            var decoded = self.objects.iterator();
            while (decoded.next()) |entry| if (entry.value_ptr.decoded) |data| {
                try index.decoded_sections.put(self.alloc, entry.value_ptr.offset, data);
            };
            index.decoded_bytes = self.decoded_bytes;
            index = try xref.rebuild(self.alloc, bytes, index, self.decoded_limit);
        }
    }
    fn loadSelected(self: *Pdf, bytes: []const u8, index: *xref.Index) Error!void {
        self.decoded_bytes = index.decoded_bytes;
        self.trailer = index.trailer;
        if (!index.repaired and index.encrypted) return error.EncryptedPdf;
        var it = index.entries.iterator();
        while (it.next()) |entry| switch (entry.value_ptr.*) {
            .plain => |plain| {
                const at_offset = xref.objectAt(self.alloc, bytes, plain.offset) catch |err| switch (err) {
                    error.InvalidPdf => null,
                    else => return err,
                };
                const object = if (at_offset != null and at_offset.?.id == entry.key_ptr.* and at_offset.?.generation == plain.generation) at_offset.? else {
                    // Leave this entry unresolved. Root/page validation may
                    // rebuild, but damaged content is not a recovery trigger.
                    try self.bad_plain.put(self.alloc, entry.key_ptr.*, {});
                    continue;
                };
                try self.objects.put(self.alloc, object.id, .{ .value = object.value, .generation = object.generation, .stream = object.stream, .offset = object.offset, .decoded = index.decoded_sections.get(object.offset) });
            },
            else => {},
        };
        var loaded: std.AutoHashMapUnmanaged(u32, void) = .empty;
        it = index.entries.iterator();
        while (it.next()) |entry| if (entry.value_ptr.* == .compressed) {
            const owner = entry.value_ptr.compressed.stream;
            if (loaded.contains(owner)) continue;
            const object = self.objects.get(owner) orelse continue;
            if (object.generation != 0 or !(object.value.get("Type") orelse @as(Value, .null)).named("ObjStm")) continue;
            try self.objectStream(owner, index);
            try loaded.put(self.alloc, owner, {});
        };
        it = index.entries.iterator();
        while (it.next()) |entry| if (entry.value_ptr.* == .compressed and !self.objects.contains(entry.key_ptr.*)) return error.InvalidPdf;
    }
    // Catalog.getPageDict checks page ordinals, respecting subtree Count, rather
    // than blindly following the final physical child for checkLastPage.
    fn pageDictAt(self: *Pdf, pages: Value, target: usize) Error!Value {
        var nodes: std.ArrayList(Value) = .empty;
        var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
        if (pages == .ref) try visited.put(self.alloc, (@as(u64, pages.ref.generation) << 32) | pages.ref.id, {});
        try nodes.append(self.alloc, try self.resolve(pages));
        var ordinal: usize = 0;
        var steps: usize = 0;
        while (nodes.pop()) |node_value| {
            steps += 1;
            if (steps > 100_000) return error.PdfLimit;
            var node = node_value;
            if (node == .ref) {
                const key = (@as(u64, node.ref.generation) << 32) | node.ref.id;
                if (visited.contains(key)) return error.InvalidPdf;
                try visited.put(self.alloc, key, {});
                node = try self.resolve(node);
                if (node == .dict) {
                    const kind = try self.resolve(node.get("Type") orelse @as(Value, .null));
                    if (kind.named("Page") or node.get("Kids") == null) {
                        if (ordinal == target) return node;
                        ordinal += 1;
                        continue;
                    }
                }
                try nodes.append(self.alloc, node);
                continue;
            }
            if (node != .dict) return error.InvalidPdf;
            const count = try self.resolve(node.get("Count") orelse @as(Value, .null));
            if (count.integer()) |n| if (n <= target - ordinal) {
                ordinal += n;
                continue;
            };
            const kids = try self.resolve(node.get("Kids") orelse @as(Value, .null));
            if (kids != .array) {
                const kind = try self.resolve(node.get("Type") orelse @as(Value, .null));
                if (kind.named("Page") or node.get("Kids") == null) {
                    if (ordinal == target) return node;
                    ordinal += 1;
                    continue;
                }
                return error.InvalidPdf;
            }
            if (kids.array.len > 100_000 - nodes.items.len) return error.PdfLimit;
            var i = kids.array.len;
            while (i != 0) {
                i -= 1;
                try nodes.append(self.alloc, kids.array[i]);
            }
        }
        return error.InvalidPdf;
    }
    /// Match indexObjects' trailer choice after its selected compressed members
    /// are loaded. Validation never decodes an object stream a second time.
    fn recoveryTrailer(self: *Pdf, index: *const xref.Index) Error!Value {
        var encrypted = false;
        for (index.recovery_trailers) |dict| if (dict.get("Encrypt") != null) {
            encrypted = true;
        };
        var candidate: Value = .null;
        var validation_error = false;
        for (0..2) |pass| {
            if (pass == 1) {
                if (!validation_error) break;
                // PDFjs retries only after an exception. A lower physical
                // generation may then satisfy a higher-generation reference.
                self.generation_fallback = true;
            }
            for (index.recovery_trailers) |dict| {
                const valid_count = self.trailerPagesValid(dict) catch |err| switch (err) {
                    error.InvalidPdf => {
                        validation_error = true;
                        continue;
                    },
                    else => return err,
                };
                if (valid_count) |valid| {
                    if (valid and (!encrypted or dict.get("Encrypt") != null) and dict.get("ID") != null) return dict;
                    candidate = dict;
                }
            }
        }
        if (candidate != .null) return candidate;
        if (index.top_dict != .null) return index.top_dict;
        if (index.recovery_trailers.len == 0) {
            // JS sparse-array property iteration visits integer keys in numeric
            // order, independently of physical insertion/hash iteration order.
            var first_id: ?u32 = null;
            var first: Value = .null;
            var it = self.objects.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.value.get("Root") == null) continue;
                if (first_id == null or entry.key_ptr.* < first_id.?) {
                    first_id = entry.key_ptr.*;
                    first = entry.value_ptr.value;
                }
            }
            if (first_id != null) return first;
        }
        return error.InvalidPdf;
    }
    fn trailerPagesValid(self: *Pdf, dict: Value) Error!?bool {
        const root = try self.resolve(dict.get("Root") orelse @as(Value, .null));
        if (root != .dict) return null;
        const pages = try self.resolve(root.get("Pages") orelse @as(Value, .null));
        if (pages != .dict) return null;
        const count = try self.resolve(pages.get("Count") orelse @as(Value, .null));
        return count == .number and std.math.isFinite(count.number) and @floor(count.number) == count.number;
    }
    fn objectStream(self: *Pdf, id: u32, index: *const xref.Index) Error!void {
        const owner = self.objects.get(id).?;
        const value = owner.value;
        const n = (value.get("N") orelse return error.InvalidPdf).integer() orelse return error.InvalidPdf;
        const first = (value.get("First") orelse return error.InvalidPdf).integer() orelse return error.InvalidPdf;
        if (n > 100_000) return error.PdfLimit;
        const bytes = try self.stream(.{ .ref = .{ .id = id, .generation = 0 } });
        if (first > bytes.len) return error.InvalidPdf;
        var header: Parser = .{ .alloc = self.alloc, .data = bytes[0..first] };
        const members = try self.alloc.alloc(u32, n);
        const offsets = try self.alloc.alloc(usize, n);
        for (members, offsets, 0..) |*member, *offset, i| {
            const id_tok = try header.next();
            const offset_tok = try header.next();
            if (id_tok.kind != .number or offset_tok.kind != .number) return error.InvalidPdf;
            member.* = std.fmt.parseInt(u32, id_tok.bytes, 10) catch return error.InvalidPdf;
            offset.* = std.fmt.parseInt(usize, offset_tok.bytes, 10) catch return error.InvalidPdf;
            if (offset.* > bytes.len - first or (i != 0 and offset.* <= offsets[i - 1])) return error.InvalidPdf;
        }
        if ((try header.next()).kind != .eof) return error.InvalidPdf;
        for (members, offsets, 0..) |member, offset, i| {
            if (index.entries.get(member)) |selected| switch (selected) {
                .free, .plain => continue,
                .compressed => |compressed| {
                    if (compressed.stream != id) continue;
                    // fetchCompressed repairs an incorrect member index from
                    // the actual header only when this owner stream matches.
                },
            } else continue;
            const end = if (i + 1 < n) first + offsets[i + 1] else bytes.len;
            var p: Parser = .{ .alloc = self.alloc, .data = bytes[first + offset .. end] };
            const v = try p.value(0);
            if ((try p.next()).kind != .eof) return error.InvalidPdf;
            if (!self.objects.contains(member) and self.objects.count() >= 100_000) return error.PdfLimit;
            try self.objects.put(self.alloc, member, .{ .value = v, .offset = owner.offset });
        }
    }
    fn stream(self: *Pdf, v: Value) Error![]const u8 {
        if (v != .ref) return error.InvalidPdf;
        const object = self.objects.getPtr(v.ref.id) orelse return error.InvalidPdf;
        if (object.decoded) |d| return d;
        var data = object.stream orelse return error.InvalidPdf;
        const dict = object.value;
        if (dict.get("Length")) |length| {
            const n = (try self.resolve(length)).integer() orelse return error.InvalidPdf;
            if (n > data.len) return error.InvalidPdf;
            data = data[0..n];
        }
        if (dict.get("Filter")) |raw| {
            const filter = try self.resolve(raw);
            const list = if (filter == .array) filter.array else &[_]Value{filter};
            const params = try self.resolve(dict.get("DecodeParms") orelse .null);
            for (list, 0..) |f, i| {
                const name = try self.resolve(f);
                if (name != .name) return error.InvalidPdf;
                const opt = if (params == .array and i < params.array.len) try self.resolve(params.array[i]) else if (params == .dict) params else .null;
                data = try filters.decode(self.alloc, name.name, data, opt, self.decoded_limit - self.decoded_bytes);
                self.decoded_bytes += data.len;
            }
        }
        object.decoded = data;
        return data;
    }
    fn walk(self: *Pdf, reference: Value, resources: Value, depth: usize) Error!void {
        if (depth > 100 or self.page_count > 100_000) return error.PdfLimit;
        if (reference != .ref) return error.InvalidPdf;
        const id = reference.ref.id;
        if (self.path.contains(id)) return error.InvalidPdf;
        try self.path.put(self.alloc, id, {});
        defer _ = self.path.remove(id);
        const node = try self.resolve(reference);
        const own_resources = if (node.get("Resources")) |r| try self.resolve(r) else resources;
        const kind = node.get("Type") orelse return error.InvalidPdf;
        if (kind.named("Pages")) {
            const kids = try self.resolve(node.get("Kids") orelse return error.InvalidPdf);
            if (kids != .array) return error.InvalidPdf;
            for (kids.array) |child| try self.walk(child, own_resources, depth + 1);
        } else if (kind.named("Page")) {
            self.page_count += 1;
            if (self.page_count > self.max_pages) return;
            var text: std.ArrayList(u8) = .empty;
            var state: Text = .{ .pdf = self, .resources = own_resources, .out = &text };
            if (node.get("Contents")) |raw| {
                const contents = try self.resolve(raw);
                if (contents == .array) {
                    for (contents.array) |item| try state.content(try self.stream(item), 0);
                } else try state.content(try self.stream(raw), 0);
            }
            const collapsed = try collapse(self.alloc, text.items);
            if (collapsed.len != 0) try self.pages.append(self.alloc, .{ .num = self.page_count, .text = collapsed });
        } else return error.InvalidPdf;
    }
    fn document(self: *Pdf) Error!Document {
        var root = self.trailer.get("Root");
        if (root == null) {
            var it = self.objects.iterator();
            while (it.next()) |entry| if (entry.value_ptr.value.get("Type")) |kind| if (kind.named("Catalog")) {
                root = .{ .ref = .{ .id = entry.key_ptr.*, .generation = entry.value_ptr.generation } };
                break;
            };
        }
        const catalog = try self.resolve(root orelse return error.InvalidPdf);
        try self.walk(catalog.get("Pages") orelse return error.InvalidPdf, .null, 0);
        if (self.page_count == 0) return error.InvalidPdf;
        var title: ?[]const u8 = null;
        var author: ?[]const u8 = null;
        if (self.trailer.get("Info")) |reference| {
            const info = try self.resolve(reference);
            if (info.get("Title")) |raw| {
                const v = try self.resolve(raw);
                if (v == .string) title = credential.trim(try fonts.metadata(self.alloc, v.string));
            }
            if (info.get("Author")) |raw| {
                const v = try self.resolve(raw);
                if (v == .string) author = try fonts.metadata(self.alloc, v.string);
            }
        }
        return .{ .pages = self.pages.items, .num_pages = self.page_count, .title = title, .author = author };
    }
};

const Saved = struct { decoder: ?fonts.Decoder, position: layout.State, selected_font: ?[]const u8 };
const Text = struct {
    pdf: *Pdf,
    resources: Value,
    out: *std.ArrayList(u8),
    in_text: bool = false,
    decoder: ?fonts.Decoder = null,
    /// PDFjs StateManager.save/restore includes the selected font. Decoders'
    /// mapping tables are immutable after init and remain owned by the arena.
    saved_fonts: std.ArrayList(Saved) = .empty,
    position: layout.State = .{},
    items: layout.Items = .{},
    selected_font: ?[]const u8 = null,
    descendant_unicode: ?[]const u8 = null,

    fn legacy(self: *const Text) bool {
        return if (self.decoder) |decoder| decoder.legacy_widths != null else false;
    }
    fn number(value: Value) Error!f64 {
        if (value != .number or !std.math.isFinite(value.number)) return error.InvalidPdf;
        return value.number;
    }
    fn matrix(values: []const Value) Error!layout.Matrix {
        if (values.len != 6) return error.InvalidPdf;
        var result: layout.Matrix = undefined;
        for (&result, values) |*entry, value| entry.* = try number(value);
        return result;
    }
    fn show(self: *Text, value: Value) Error!void {
        if (!self.in_text) return error.InvalidPdf;
        if (value == .array) {
            for (value.array) |item| switch (item) {
                .string => try self.show(item),
                .number => |n| {
                    self.position.adjust(n);
                    if (!self.legacy() and n < -100) try self.out.append(self.pdf.alloc, ' ');
                },
                else => return error.InvalidPdf,
            };
        } else if (value == .string) {
            if (self.decoder) |*decoder| {
                if (decoder.legacy_widths) |widths| {
                    for (value.string) |byte| try self.items.glyph(self.pdf.alloc, self.out, &self.position, decoder.legacy_text.?[byte], widths[byte], byte);
                } else try decoder.append(self.out, value.string);
            } else return error.InvalidPdf;
        } else return error.InvalidPdf;
    }
    fn selectFont(self: *Text, name: Value) Error!void {
        if (name != .name) return error.InvalidPdf;
        const map = try self.pdf.resolve((try self.pdf.get(self.resources, "Font")) orelse return error.InvalidPdf);
        var font = try self.pdf.resolve(map.get(name.name) orelse return error.InvalidPdf);
        if (font != .dict) return error.InvalidPdf;
        const entries = try self.pdf.alloc.dupe(syntax.Entry, font.dict);
        self.descendant_unicode = null;
        var encoding: ?[]const u8 = null;
        var unicode: ?[]const u8 = null;
        for (entries) |*entry| {
            const is_encoding = std.mem.eql(u8, entry.key, "Encoding");
            const is_unicode = std.mem.eql(u8, entry.key, "ToUnicode");
            if (std.mem.eql(u8, entry.key, "DescendantFonts")) {
                const value = try self.pdf.resolve(entry.value);
                if (value == .array and value.array.len != 0) {
                    const descendants = try self.pdf.alloc.dupe(Value, value.array);
                    descendants[0] = try self.descendantFont(descendants[0]);
                    entry.value = .{ .array = descendants };
                } else entry.value = try self.descendantFont(value);
                continue;
            }
            if (!is_encoding and !is_unicode and !std.mem.eql(u8, entry.key, "FontDescriptor")) continue;
            const raw = entry.value;
            entry.value = try self.pdf.resolve(raw);
            if (raw == .ref) {
                const object = self.pdf.objects.get(raw.ref.id) orelse return error.InvalidPdf;
                if (object.stream != null) {
                    if (is_encoding) encoding = try self.pdf.stream(raw);
                    if (is_unicode) unicode = try self.pdf.stream(raw);
                }
            }
        }
        font = .{ .dict = entries };
        var descendant = font.get("DescendantFonts") orelse @as(Value, .null);
        if (descendant == .array and descendant.array.len != 0) descendant = descendant.array[0];
        if (descendant.get("ToUnicode") != null) unicode = self.descendant_unicode;
        self.decoder = try fonts.Decoder.initEncoding(self.pdf.alloc, font, unicode, encoding);
        self.selected_font = name.name;
    }
    fn descendantFont(self: *Text, reference: Value) Error!Value {
        const font = try self.pdf.resolve(reference);
        if (font != .dict) return font;
        const entries = try self.pdf.alloc.dupe(syntax.Entry, font.dict);
        for (entries) |*entry| {
            if (std.mem.eql(u8, entry.key, "CIDSystemInfo")) {
                entry.value = try self.pdf.resolve(entry.value);
                if (entry.value == .dict) {
                    const info = try self.pdf.alloc.dupe(syntax.Entry, entry.value.dict);
                    for (info) |*field| if (std.mem.eql(u8, field.key, "Registry") or std.mem.eql(u8, field.key, "Ordering")) {
                        field.value = try self.pdf.resolve(field.value);
                    };
                    entry.value = .{ .dict = info };
                }
            } else if (std.mem.eql(u8, entry.key, "ToUnicode")) {
                const raw = entry.value;
                entry.value = try self.pdf.resolve(raw);
                if (raw == .ref) {
                    const object = self.pdf.objects.get(raw.ref.id) orelse return error.InvalidPdf;
                    if (object.stream != null) self.descendant_unicode = try self.pdf.stream(raw);
                }
            } else if (std.mem.eql(u8, entry.key, "FontDescriptor") or std.mem.eql(u8, entry.key, "FirstChar") or std.mem.eql(u8, entry.key, "BaseFont") or std.mem.eql(u8, entry.key, "Encoding")) {
                entry.value = try self.pdf.resolve(entry.value);
            } else if (std.mem.eql(u8, entry.key, "Widths")) {
                entry.value = try self.pdf.resolve(entry.value);
                if (entry.value == .array) {
                    const widths = try self.pdf.alloc.dupe(Value, entry.value.array);
                    for (widths) |*width| width.* = try self.pdf.resolve(width.*);
                    entry.value = .{ .array = widths };
                }
            }
        }
        return .{ .dict = entries };
    }
    fn content(self: *Text, bytes: []const u8, depth: usize) Error!void {
        if (depth > 30) return error.PdfLimit;
        var p: Parser = .{ .alloc = self.pdf.alloc, .data = bytes };
        var operands: std.ArrayList(Value) = .empty;
        const Op = enum { bt, et, tf, text, quote, position, parameter, transform, form, image, save, restore };
        const ops = std.StaticStringMap(Op).initComptime(.{
            .{ "BT", .bt },       .{ "ET", .et },        .{ "Tf", .tf },        .{ "Tj", .text },      .{ "TJ", .text },      .{ "'", .quote },      .{ "\"", .quote },
            .{ "Td", .position }, .{ "TD", .position },  .{ "T*", .position },  .{ "Tm", .position },  .{ "Do", .form },      .{ "BI", .image },     .{ "q", .save },
            .{ "Q", .restore },   .{ "Tc", .parameter }, .{ "Tw", .parameter }, .{ "Tz", .parameter }, .{ "TL", .parameter }, .{ "Ts", .parameter }, .{ "cm", .transform },
        });
        while (true) {
            const saved = p.pos;
            const tok = try p.next();
            if (tok.kind == .eof) break;
            if (tok.kind != .word) {
                p.pos = saved;
                try operands.append(self.pdf.alloc, try p.value(0));
                if (operands.items.len > 1000) return error.PdfLimit;
                continue;
            }
            if (ops.get(tok.bytes)) |op| switch (op) {
                .save => {
                    if (operands.items.len != 0) return error.InvalidPdf;
                    if (self.saved_fonts.items.len == 1000) return error.PdfLimit;
                    try self.saved_fonts.append(self.pdf.alloc, .{ .decoder = self.decoder, .position = self.position, .selected_font = self.selected_font });
                },
                .restore => {
                    if (operands.items.len != 0) return error.InvalidPdf;
                    // Like PDFjs StateManager, an unmatched restore is a no-op.
                    if (self.saved_fonts.items.len != 0) {
                        const state = self.saved_fonts.items[self.saved_fonts.items.len - 1];
                        self.decoder = state.decoder;
                        self.position = state.position;
                        self.selected_font = state.selected_font;
                        self.saved_fonts.items.len -= 1;
                    }
                },
                .bt => {
                    self.in_text = true;
                    self.position.begin();
                },
                .et => {
                    self.in_text = false;
                    if (!self.legacy()) try self.out.append(self.pdf.alloc, ' ');
                },
                .tf => {
                    if (operands.items.len != 2) return error.InvalidPdf;
                    const size = try number(operands.items[1]);
                    const same_font = if (self.selected_font) |old| operands.items[0] == .name and std.mem.eql(u8, old, operands.items[0].name) else false;
                    if (self.legacy() and (!same_font or size != self.position.size)) try self.items.flush(self.pdf.alloc, self.out);
                    try self.selectFont(operands.items[0]);
                    self.position.size = size;
                },
                .text, .quote => {
                    if (operands.items.len == 0) return error.InvalidPdf;
                    if (op == .quote) {
                        self.position.next();
                        if (std.mem.eql(u8, tok.bytes, "\"")) {
                            if (operands.items.len != 3) return error.InvalidPdf;
                            self.position.word_spacing = try number(operands.items[0]);
                            self.position.char_spacing = try number(operands.items[1]);
                        }
                        if (!self.legacy()) try self.out.append(self.pdf.alloc, ' ');
                    }
                    try self.show(operands.items[operands.items.len - 1]);
                },
                .position => if (self.in_text) {
                    if (std.mem.eql(u8, tok.bytes, "Tm")) {
                        self.position.setMatrix(try matrix(operands.items));
                    } else if (std.mem.eql(u8, tok.bytes, "T*")) {
                        if (operands.items.len != 0) return error.InvalidPdf;
                        self.position.next();
                    } else {
                        if (operands.items.len != 2) return error.InvalidPdf;
                        const x = try number(operands.items[0]);
                        const y = try number(operands.items[1]);
                        if (std.mem.eql(u8, tok.bytes, "TD")) self.position.leading = -y;
                        self.position.move(x, y);
                    }
                    if (!self.legacy()) try self.out.append(self.pdf.alloc, ' ');
                },
                .parameter => {
                    if (operands.items.len != 1) return error.InvalidPdf;
                    const value = try number(operands.items[0]);
                    if (std.mem.eql(u8, tok.bytes, "Tc")) self.position.char_spacing = value else if (std.mem.eql(u8, tok.bytes, "Tw")) self.position.word_spacing = value else if (std.mem.eql(u8, tok.bytes, "Tz")) self.position.hscale = value / 100 else if (std.mem.eql(u8, tok.bytes, "TL")) self.position.leading = value else self.position.rise = value;
                },
                .transform => self.position.concat(try matrix(operands.items)),
                .form => {
                    if (operands.items.len != 1 or operands.items[0] != .name) return error.InvalidPdf;
                    const map = try self.pdf.resolve((try self.pdf.get(self.resources, "XObject")) orelse return error.InvalidPdf);
                    const ref = map.get(operands.items[0].name) orelse return error.InvalidPdf;
                    const form = try self.pdf.resolve(ref);
                    if ((form.get("Subtype") orelse @as(Value, .null)).named("Form")) {
                        // PDFjs clones TextState into a fresh StateManager for
                        // each Form: inherit the selected font, isolate q/Q.
                        var nested: Text = .{ .pdf = self.pdf, .resources = if (form.get("Resources")) |r| try self.pdf.resolve(r) else self.resources, .out = self.out, .decoder = self.decoder, .position = self.position, .selected_font = self.selected_font };
                        try nested.content(try self.pdf.stream(ref), depth + 1);
                    }
                },
                .image => {
                    while (true) {
                        const item = try p.next();
                        if (item.kind == .eof) return error.InvalidPdf;
                        if (item.kind == .word and std.mem.eql(u8, item.bytes, "ID")) break;
                    }
                    var cursor = p.pos;
                    var end: ?usize = null;
                    while (std.mem.indexOfPos(u8, bytes, cursor, "EI")) |at| {
                        if (at > 0 and syntax.white(bytes[at - 1]) and (at + 2 == bytes.len or syntax.white(bytes[at + 2]))) {
                            end = at + 2;
                            break;
                        }
                        cursor = at + 2;
                    }
                    p.pos = end orelse return error.InvalidPdf;
                },
            };
            operands.clearRetainingCapacity();
        }
    }
};
fn collapse(alloc: Allocator, bytes: []const u8) Error![]const u8 {
    // PDFjs numeric CID maps can retain lone UTF16 units. Whitespace collapse
    // operates on the JS string before the later UTF8 file-encoding boundary.
    const view = std.unicode.Wtf8View.init(bytes) catch return error.InvalidText;
    var it = view.iterator();
    var out: std.ArrayList(u8) = .empty;
    var pending = false;
    while (it.nextCodepoint()) |cp| {
        if (credential.jsWhitespace(cp)) pending = true else {
            if (pending and out.items.len != 0) try out.append(alloc, ' ');
            pending = false;
            try @import("web_access_pdf_cmap.zig").appendPoint(alloc, &out, cp);
        }
    }
    return out.items;
}
pub fn extract(alloc: Allocator, bytes: []const u8, max_pages: usize) Allocator.Error!Outcome {
    var pdf: Pdf = .{ .alloc = alloc, .max_pages = max_pages };
    const doc = blk: {
        pdf.load(bytes) catch |err| break :blk err;
        break :blk pdf.document();
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPdf => return .{ .failed = "Invalid PDF structure." },
        else => return .{ .failed = try std.fmt.allocPrint(alloc, "PDF reader failed: {s}", .{@errorName(err)}) },
    };
    return .{ .document = doc };
}
pub fn read(alloc: Allocator, bytes: []const u8) Allocator.Error!Result {
    return switch (try extract(alloc, bytes, 100_000)) {
        .document => |d| .{ .pages = d.pages },
        .failed => |m| .{ .failed = m },
    };
}

test "P23-XREF cross-reference and page content share one decoded byte budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Current xref: 35 bytes; selected ObjStm: 121; selected content: 55.
    // The page and ObjStm fit alone (176), but the document total is 211.
    var pdf: Pdf = .{ .alloc = arena.allocator(), .max_pages = 100, .decoded_limit = 200 };
    try pdf.load(@embedFile("web_access_pdf_incremental_compressed_fixture.pdf"));
    try std.testing.expectError(error.PdfLimit, pdf.document());
}

test "P23-PDF-REPAIR fallback does not reset or duplicate the decoded allowance" {
    for ([_]struct { bytes: []const u8, decoded: usize }{
        .{ .bytes = @embedFile("web_access_pdf_recovery_page_offset_fixture.pdf"), .decoded = 90 },
        // Malformed xref 35 + physical OLD content 49. Replaying the already
        // decoded malformed section must not charge it a second time.
        .{ .bytes = @embedFile("web_access_pdf_repair_width_fixture.pdf"), .decoded = 84 },
        // Normal loading spent 35 on xref and 121 on the selected ObjStm
        // before Root validation requested a rebuild; OLD content adds 49.
        .{ .bytes = @embedFile("web_access_pdf_recovery_missing_root_fixture.pdf"), .decoded = 205 },
        // Root rebuild selects the same ObjStm: xref35 + ObjStm121 + page55.
        .{ .bytes = @embedFile("web_access_pdf_recovery_replay_stream_fixture.pdf"), .decoded = 211 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var pdf: Pdf = .{ .alloc = arena.allocator(), .max_pages = 100, .decoded_limit = case.decoded - 1 };
        try pdf.load(case.bytes);
        try std.testing.expectError(error.PdfLimit, pdf.document());
        var exact: Pdf = .{ .alloc = arena.allocator(), .max_pages = 100, .decoded_limit = case.decoded };
        try exact.load(case.bytes);
        _ = try exact.document();
        try std.testing.expectEqual(case.decoded, exact.decoded_bytes);
    }
}
