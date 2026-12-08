//! Owned image payloads shared by fetch and native media helpers.
const std = @import("std");
pub const Image = struct {
    /// Base64 text, as in pi-web-access ExtractedContent.thumbnail.data.
    data: []u8,
    mime: []u8,
    pub fn deinit(self: Image, a: std.mem.Allocator) void {
        a.free(self.data);
        a.free(self.mime);
    }
};
pub const Frame = struct {
    image: Image,
    timestamp: []u8,
    pub fn deinit(self: Frame, a: std.mem.Allocator) void {
        self.image.deinit(a);
        a.free(self.timestamp);
    }
};
