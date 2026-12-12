//! Pi RPC image parts are base64 payloads, never local paths. The reader
//! owns the request only through dispatch. Queued and running messages
//! each need independent ownership beyond that point.
const std = @import("std");
const file_args = @import("file_args.zig");
const Allocator = std.mem.Allocator;
const Part = @import("../core/providers/api.zig").ImagePart;
const Value = std.json.Value;
pub const Images = []const Part;
pub const Groups = []const Images;

pub fn free(a: Allocator, images: Images) void {
    for (images) |image| {
        a.free(image.data);
        a.free(image.mime_type);
    }
    a.free(images);
}

fn copy(a: Allocator, part: Part) !Part {
    const mime = try a.dupe(u8, part.mime_type);
    errdefer a.free(mime);
    return .{ .mime_type = mime, .data = try a.dupe(u8, part.data) };
}

pub fn dupe(a: Allocator, source: Images) !Images {
    const out = try a.alloc(Part, source.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |image| {
            a.free(image.data);
            a.free(image.mime_type);
        }
        a.free(out);
    }
    for (source, out) |image, *slot| {
        slot.* = try copy(a, image);
        done += 1;
    }
    return out;
}

pub fn freeGroups(a: Allocator, groups: Groups) void {
    for (groups) |group| free(a, group);
    a.free(groups);
}

pub fn dupeGroups(a: Allocator, source: Groups) !Groups {
    for (source) |group| {
        if (group.len > 0) break;
    } else return &.{};
    const out = try a.alloc(Images, source.len);
    @memset(out, &.{});
    errdefer freeGroups(a, out);
    for (source, out) |images, *slot| slot.* = try dupe(a, images);
    return out;
}

fn string(item: Value, key: []const u8) ![]const u8 {
    if (item != .object) return error.InvalidImage;
    const value = item.object.get(key) orelse return error.InvalidImage;
    return if (value == .string) value.string else error.InvalidImage;
}

fn read(a: Allocator, item: Value) !Part {
    if (!std.mem.eql(u8, try string(item, "type"), "image")) return error.InvalidImage;
    const mime = try string(item, "mimeType");
    if (!std.mem.eql(u8, mime, "image/png") and !std.mem.eql(u8, mime, "image/jpeg") and
        !std.mem.eql(u8, mime, "image/gif") and !std.mem.eql(u8, mime, "image/webp")) return error.InvalidImage;
    const data = try string(item, "data");
    return copy(a, .{ .mime_type = mime, .data = data });
}

pub fn prepare(a: Allocator, body: Value, text: []const u8, auto_resize: bool) !?file_args.Content {
    if (body != .array) return error.InvalidImage;
    const items = body.array.items;
    if (items.len == 0) return null;
    const images = try a.alloc(Part, items.len);
    @memset(images, .{ .mime_type = "", .data = "" });
    const owned_text = a.dupe(u8, text) catch |err| {
        a.free(images);
        return err;
    };
    var content = file_args.Content{ .text = owned_text, .images = images };
    errdefer content.deinit(a);
    for (items, images) |item, *slot| {
        slot.* = try read(a, item);
        if (!auto_resize and slot.data.len >= file_args.max_image_base64_bytes) return error.ImagePayloadTooLarge;
    }
    file_args.normalizePromptImages(a, &content, .{ .auto_resize_images = auto_resize, .strict_inline = true }) catch |err| switch (err) {
        error.InvalidImageData => return error.InvalidImage,
        else => return err,
    };
    for (content.images) |image| {
        if (image.data.len >= file_args.max_image_base64_bytes) return error.ImagePayloadTooLarge;
    }
    return content;
}

const sample_png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const fixture =
    \\[{"type":"image","mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}]
;

fn exerciseOwnership(a: Allocator, input: Value) !void {
    var content = (try prepare(a, input, "note", false)).?;
    defer content.deinit(a);
    const groups = try dupeGroups(a, &.{ &.{}, content.images, content.images });
    defer freeGroups(a, groups);
    try std.testing.expectEqual(@as(usize, 3), groups.len);
    try std.testing.expectEqual(@as(usize, 0), groups[0].len);
    try std.testing.expectEqualStrings(sample_png, groups[1][0].data);
    try std.testing.expect(groups[2][0].data.ptr != groups[1][0].data.ptr);
    try std.testing.expect(groups[1][0].mime_type.ptr != content.images[0].mime_type.ptr);
}

test "PZZ RPC attachment ownership and mixed batch allocation failures" {
    const a = std.testing.allocator;
    var input = try std.json.parseFromSlice(Value, a, fixture, .{});
    defer input.deinit();
    try std.testing.checkAllAllocationFailures(a, exerciseOwnership, .{input.value});
}

test "PZZ RPC attachment truncated images fail with autoResize enabled or disabled" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        \\[{"type":"image","mimeType":"image/gif","data":"R0lGYmFkAQABAA=="}]
        ,
        \\[{"type":"image","mimeType":"image/gif","data":"R0lGODlhAQABAA=="}]
        ,
        \\[{"type":"image","mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB"}]
        ,
        \\[{"type":"image","mimeType":"image/jpeg","data":"/9j/wAARCAABAAE="}]
        ,
        \\[{"type":"image","mimeType":"image/webp","data":"UklGRhYAAABXRUJQVlA4WAoAAAAAAAAAAAAAAAAA"}]
        ,
        \\[{"type":"image","mimeType":"image/webp","data":"UklGRhYAAABXRUJQVlA4TAoAAAAAAAAAAAAAAAAA"}]
        ,
    }) |encoded| {
        var value = try std.json.parseFromSlice(Value, a, encoded, .{});
        defer value.deinit();
        for ([_]bool{ true, false }) |resize| {
            if (prepare(a, value.value, "note", resize)) |result| {
                var content = result.?;
                defer content.deinit(a);
                return error.AcceptedTruncatedAttachment;
            } else |err| try std.testing.expectEqual(error.InvalidImage, err);
        }
    }
}

test "PZZ RPC attachments reject malformed values, bytes and mismatched types before acceptance" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "null", "{}", "[false]", "[{}]",
        \\[{"type":"image","mimeType":"image/png","data":"@@@@@"}]
        ,
        \\[{"type":"image","mimeType":"image/png","data":"dGV4dA=="}]
        ,
        \\[{"type":"image","mimeType":"image/gif","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}]
        ,
        \\[{"type":"file","mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}]
        ,
    }) |encoded| {
        var value = try std.json.parseFromSlice(Value, a, encoded, .{});
        defer value.deinit();
        try std.testing.expectError(error.InvalidImage, prepare(a, value.value, "note", true));
    }
    var empty = try std.json.parseFromSlice(Value, a, "[]", .{});
    defer empty.deinit();
    try std.testing.expect(try prepare(a, empty.value, "plain", true) == null);
}
