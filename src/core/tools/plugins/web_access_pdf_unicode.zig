//! Gemini's NFKC/lowercase/P+S+whitespace title comparison uses the same
//! vendored Unicode implementation as content-find; no second table or JS VM.
const std = @import("std");
const unicode = @import("web_access_unicode.zig");
pub fn normalize(alloc: std.mem.Allocator, title: []const u8) std.mem.Allocator.Error![]const u8 {
    return unicode.normalizeTitle(alloc, title);
}
