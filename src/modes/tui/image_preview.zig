//! Local image inspector. The frame renderer can display it even when the
//! terminal does not implement a graphics protocol.
const std = @import("std");
const frame = @import("frame.zig");
const ui = @import("subagents_ui.zig");
const files = @import("../../app/file_args.zig");
const cleanLabel = @import("files_widget.zig").sanitizeTerminalLabel;
const png = @import("../../core/image_decode.zig");
const jpeg = @import("../../core/image_jpeg.zig");
const gif = @import("../../core/image_gif.zig");
const webp = @import("../../core/image_webp.zig");
const mimeType = @import("../../core/tools/pi_exec.zig").detectImageMime;

pub const Preview = struct {
    name: []u8,
    image: png.Image,

    pub fn open(a: std.mem.Allocator, argument: []const u8) !Preview {
        var path = std.mem.trim(u8, argument, " \t");
        if (path.len >= 2 and (path[0] == '"' or path[0] == '\'') and path[0] == path[path.len - 1]) {
            path = path[1 .. path.len - 1];
        }
        if (path.len == 0) return error.EmptyFilePath;
        const bytes = try files.readPreviewBytes(a, path);
        defer a.free(bytes);
        var image = try decode(a, bytes);
        errdefer image.deinit(a);
        return .{ .name = try cleanLabel(a, std.fs.path.basename(path)), .image = image };
    }

    pub fn deinit(self: *Preview, a: std.mem.Allocator) void {
        a.free(self.name);
        self.image.deinit(a);
    }

    fn decode(a: std.mem.Allocator, bytes: []const u8) !png.Image {
        const mime = mimeType(bytes[0..@min(bytes.len, files.sniff_bytes)]) orelse return error.UnsupportedImage;
        if (std.mem.eql(u8, mime, "image/png")) return png.decodeBytes(a, bytes) orelse error.InvalidImage;
        if (std.mem.eql(u8, mime, "image/gif")) return (try gif.decodeBytes(a, bytes)) orelse error.InvalidImage;
        if (std.mem.eql(u8, mime, "image/webp")) return webp.decodeRgba(a, bytes);
        if (std.mem.eql(u8, mime, "image/jpeg")) {
            var image = (try jpeg.decodeBytes(a, bytes)) orelse return error.InvalidImage;
            errdefer image.deinit(a);
            try jpeg.orient(a, &image, jpeg.exifOrientation(bytes));
            return image;
        }
        return error.UnsupportedImage;
    }

    pub fn render(self: *const Preview, frm: *frame.Frame) !void {
        const w = frm.w;
        const h = frm.h;
        if (w == 0 or h == 0) return;
        const head = try ui.put(frm, 0, 0, w, "Image preview", ui.style(.bold));
        _ = try ui.put(frm, head + 2, 0, w, self.name, ui.style(.text));
        if (h == 1) return;
        var buf: [80]u8 = undefined;
        const foot = try std.fmt.bufPrint(&buf, "Esc close   {d} x {d} px", .{ self.image.width, self.image.height });
        _ = try ui.put(frm, 0, h - 1, w, foot, ui.style(.muted));
        if (h < 3) return;

        // One half block holds two roughly square samples in a terminal cell.
        const room_h = (h - 2) * 2;
        const sw: usize = self.image.width;
        const sh: usize = self.image.height;
        const pw = @min(w, @max(1, (sw * room_h + sh / 2) / sh));
        const ph = @min(room_h, @max(1, (sh * pw + sw / 2) / sw));
        const rows = (ph + 1) / 2;
        const left = (w - pw) / 2;
        const top = 1 + (h - 2 - rows) / 2;
        for (0..rows) |row| for (0..pw) |x| {
            const y = row * 2;
            const fg = self.sample(x, y, pw, ph);
            const bg: frame.Color = if (y + 1 < ph) .{ .rgb = self.sample(x, y + 1, pw, ph) } else .default;
            try frm.set(left + x, top + row, 0x2580, .{ .fg = .{ .rgb = fg }, .bg = bg });
        };
    }

    fn sample(self: *const Preview, x: usize, y: usize, w: usize, h: usize) u24 {
        const sx = (2 * x + 1) * self.image.width / (2 * w);
        const sy = (2 * y + 1) * self.image.height / (2 * h);
        const i = (sy * self.image.width + sx) * 4;
        const rgba = self.image.rgba[i..][0..4];
        const background: u16 = if ((x / 4 + y / 4) % 2 == 0) 56 else 80;
        const alpha: u16 = rgba[3];
        var rgb: u24 = 0;
        for (rgba[0..3]) |v| {
            const value = (@as(u16, v) * alpha + background * (255 - alpha) + 127) / 255;
            rgb = (rgb << 8) | @as(u24, value);
        }
        return rgb;
    }
};

test "image preview fits two colored samples per cell and composites transparency" {
    const a = std.testing.allocator;
    var bytes = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 0 };
    var name = [_]u8{'x'};
    const preview: Preview = .{ .name = &name, .image = .{ .width = 1, .height = 2, .rgba = &bytes } };
    var frm = try frame.Frame.init(a, 12, 5);
    defer frm.deinit(a);
    try preview.render(&frm);
    try std.testing.expectEqual(@as(u21, 0x2580), (try frm.cell(5, 2)).cp);
    const style = (try frm.cell(5, 2)).style;
    try std.testing.expectEqual(@as(u24, 0xff0000), style.fg.rgb);
    try std.testing.expectEqual(@as(u24, 0x383838), style.bg.rgb);
    try std.testing.expect((try frm.cell(1, 2)).cp != 0x2580);
}

test "image preview distinguishes unsupported bytes from invalid PNG and preserves decoded colors" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedImage, Preview.decode(a, "hello"));
    const pixels = [_]u8{ 0, 10, 255, 255, 9, 8, 7, 0 };
    const raw = try @import("../../core/tools/pi_image.zig").encodePng(a, 2, 1, &pixels);
    defer a.free(raw);
    try std.testing.expectError(error.InvalidImage, Preview.decode(a, raw[0..33]));
    var decoded = try Preview.decode(a, raw);
    defer decoded.deinit(a);
    try std.testing.expectEqualSlices(u8, &pixels, decoded.rgba);
}
