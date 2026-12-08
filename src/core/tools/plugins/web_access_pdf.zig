//! PDF extraction of `fetch_content` (`extract.ts:1208-1296`, `pdf-extract.ts`).
//! Datalab -> Gemini -> local native PDF text extraction, with the package's
//! metadata, page-limit and saved-Markdown contract.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const pdf_config = @import("web_access_pdf_config.zig");
const datalab = @import("web_access_pdf_datalab.zig");
const gemini = @import("web_access_pdf_gemini.zig");
const text_reader = @import("web_access_pdf_text.zig");

const Allocator = std.mem.Allocator;

pub const max_body: usize = 50 * 1024 * 1024 + 1;

pub const Outcome = union(enum) {
    ok: struct { title: []const u8, content: []const u8, text: []const u8 },
    failed: []const u8,
};

/// `isPDF` (`pdf-extract.ts`): content-type contains application/pdf, or the path ends `.pdf`.
const credential = @import("web_access_credential.zig");

pub fn isPdf(url: []const u8, content_type: []const u8) bool {
    if (std.mem.indexOf(u8, content_type, "application/pdf") != null) return true;
    return std.ascii.endsWithIgnoreCase(pathOnly(url), ".pdf");
}

fn pathOnly(url: []const u8) []const u8 {
    const scheme = std.mem.indexOf(u8, url, "://") orelse return url;
    const rest = url[scheme + 3 ..];
    const start = std.mem.indexOfScalar(u8, rest, '/') orelse return "";
    const tail = rest[start..];
    return tail[0 .. std.mem.indexOfAny(u8, tail, "?#") orelse tail.len];
}

/// `extractTitleFromURL`.
fn titleFromUrl(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const path = pathOnly(url);
    var name = std.fs.path.basename(path);
    if (std.ascii.endsWithIgnoreCase(name, ".pdf")) name = name[0 .. name.len - 4];
    const scheme = std.mem.indexOf(u8, url, "://") orelse 0;
    const authority_end = std.mem.indexOfAnyPos(u8, url, scheme + 3, "/?#") orelse url.len;
    if (std.mem.indexOf(u8, url[@min(scheme + 3, url.len)..authority_end], "arxiv.org") != null) {
        if (arxivId(path)) |id| name = try std.fmt.allocPrint(arena, "arxiv-{s}", .{id});
    }
    var out: std.ArrayList(u8) = .empty;
    var gap = false;
    for (name) |c| {
        if (c == '_' or c == '-' or std.ascii.isWhitespace(c)) {
            gap = true;
            continue;
        }
        if (gap and out.items.len != 0) try out.append(arena, ' ');
        gap = false;
        try out.append(arena, c);
    }
    return if (out.items.len == 0) "document" else out.items;
}

fn arxivId(path: []const u8) ?[]const u8 {
    inline for (.{ "/pdf/", "/abs/" }) |marker| {
        if (std.mem.indexOf(u8, path, marker)) |at| {
            const rest = path[at + marker.len ..];
            var i: usize = 0;
            while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
            if (i > 0 and i < rest.len and rest[i] == '.') {
                var j = i + 1;
                while (j < rest.len and std.ascii.isDigit(rest[j])) j += 1;
                if (j > i + 1) return rest[0..j];
            }
        }
    }
    return null;
}

/// `sanitizeFilename` of pdf-extract.ts.
fn sanitize(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var last_dash = false;
    for (name) |c| {
        const lower = std.ascii.toLower(c);
        var emit: ?u8 = null;
        if (std.ascii.isAlphanumeric(lower)) emit = lower else if (std.ascii.isWhitespace(c) or c == '-') emit = '-';
        const ch = emit orelse continue;
        if (ch == '-' and last_dash) continue;
        last_dash = ch == '-';
        try out.append(arena, ch);
    }
    var s = out.items[0..@min(100, out.items.len)];
    if (s.len != 0 and s[0] == '-') s = s[1..];
    if (s.len != 0 and s[s.len - 1] == '-') s = s[0 .. s.len - 1];
    return if (s.len == 0) "document" else s;
}

fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Outcome {
    return .{ .failed = try std.fmt.allocPrint(arena, fmt, args) };
}

/// Run the package's PDF path over the downloaded bytes. All strings belong to `arena`.
pub fn extract(ctx: *const plugin.Ctx, arena: Allocator, url: []const u8, body: []const u8) Allocator.Error!Outcome {
    const config = switch (try pdf_config.load(arena, ctx.env)) {
        .ok => |c| c,
        .failed => |m| return fail(arena, "{s}", .{m}),
    };
    if (!config.enabled) return fail(arena, "PDF extraction is disabled by pdf.enabled", .{});
    const limit: usize = @intFromFloat(config.max_size_mb * 1024 * 1024);
    if (body.len > limit) return fail(arena, "PDF exceeds configured pdf.maxSizeMB limit ({d} MB)", .{config.max_size_mb});
    if (ctx.canceled()) return fail(arena, "Aborted", .{});
    const title = try titleFromUrl(arena, url);
    const datalab_available = credential.has(config.datalab_key, ctx.env.get("DATALAB_API_KEY"));
    if ((config.provider == .auto or config.provider == .datalab) and datalab_available) {
        switch (try datalab.convert(ctx, arena, config, body, title)) {
            .ok => |result| return write(ctx, arena, url, title, result.markdown, result.pages, .{}),
            .failed => |message| {
                // `shouldRethrowExtractionError`: abort, credential failure, or a parse failure.
                if (ctx.canceled()) return fail(arena, "Aborted", .{});
                if (std.mem.startsWith(u8, message, "Failed to parse ") or credential.isFailure(message, "Datalab")) return .{ .failed = message };
            },
        }
    }
    if (config.provider == .auto or config.provider == .gemini) {
        switch (try gemini.extract(ctx, arena, config, body, title)) {
            .ok => |md| {
                const v = try gemini.validate(arena, md, config.max_pages, false);
                return write(ctx, arena, url, title, md, if (v == .count) v.count else 0, .{});
            },
            .unavailable => {},
            .failed => |message| {
                if (ctx.canceled()) return fail(arena, "Aborted", .{});
                if (std.mem.startsWith(u8, message, "Failed to parse ") or credential.isFailure(message, "Gemini") or credential.isFailure(message, "Gemini ADC") or credential.isFailure(message, "Cloudflare")) return .{ .failed = message };
            },
        }
    }
    const read = try text_reader.extract(arena, body, config.max_pages);
    const doc = switch (read) {
        .failed => |m| return fail(arena, "PDF extraction failed: {s}", .{m}),
        .document => |d| d,
    };
    var md: std.ArrayList(u8) = .empty;
    for (doc.pages, 0..) |p, i| {
        if (i > 0) try md.print(arena, "\n\n<!-- Page {d} -->\n\n", .{p.num});
        try md.appendSlice(arena, p.text);
    }
    const meta_title = doc.title orelse "";
    return write(ctx, arena, url, if (meta_title.len == 0) title else meta_title, md.items, doc.num_pages, .{
        .author = doc.author,
        .pages_to_extract = if (doc.num_pages > config.max_pages) config.max_pages else null,
    });
}

const WriteOptions = struct { author: ?[]const u8 = null, pages_to_extract: ?usize = null };
fn write(ctx: *const plugin.Ctx, arena: Allocator, url: []const u8, title: []const u8, markdown: []const u8, pages: usize, options: WriteOptions) Allocator.Error!Outcome {
    var lines: std.ArrayList(u8) = .empty;
    try lines.print(arena, "# {s}\n\n> Source: {s}\n> Pages: {d}", .{ title, url, pages });
    if (options.pages_to_extract) |n| try lines.print(arena, " (extracted first {d})", .{n});
    if (options.author) |author| if (author.len != 0) {
        try lines.print(arena, "\n> Author: {s}", .{author});
    };
    try lines.appendSlice(arena, "\n\n---\n");
    if (markdown.len != 0) {
        try lines.append(arena, '\n');
        try lines.appendSlice(arena, markdown);
    }
    if (options.pages_to_extract) |n| try lines.print(arena, "\n\n---\n\n*[Truncated: Only first {d} of {d} pages extracted]*", .{ n, pages });
    const content = lines.items;
    // JS keeps UTF16 units in the returned content, but Node's UTF8 file
    // encoder replaces lone surrogates. Count before that encoding boundary.
    const units = std.unicode.wtf8ToWtf16LeAlloc(arena, content) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWtf8 => return fail(arena, "PDF extraction failed: InvalidText", .{}),
    };
    const file_content = @import("web_access_unicode.zig").utf8FromUtf16(arena, units) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(arena, "PDF extraction failed: {s}", .{@errorName(err)}),
    };
    const tmp = (try ctx.env.getOwned(arena, "TMPDIR")) orelse (try ctx.env.getOwned(arena, "TEMP")) orelse (try ctx.env.getOwned(arena, "TMP")) orelse if (@import("builtin").os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";
    const dir = try std.fs.path.join(arena, &.{ tmp, "pi-web-pdf" });
    const path = try std.fs.path.join(arena, &.{ dir, try std.fmt.allocPrint(arena, "{s}.md", .{try sanitize(arena, title)}) });
    iog.makePath(std.Io.Dir.cwd(), dir) catch |err| return fail(arena, "PDF extraction failed: {s}", .{@errorName(err)});
    iog.writeFile(std.Io.Dir.cwd(), path, file_content) catch |err| return fail(arena, "PDF extraction failed: {s}", .{@errorName(err)});
    const text = try std.fmt.allocPrint(arena, "PDF extracted and saved to: {s}\n\nPages: {d}\nCharacters: {d}", .{ path, pages, units.len });
    return .{ .ok = .{ .title = title, .content = content, .text = text } };
}
