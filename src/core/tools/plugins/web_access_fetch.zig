//! What `fetch_content` fetches and how it turns a body into text (row P23).
//!
//! The package's `extract.ts` fetches with undici and then hands the HTML to
//! `linkedom` + `@mozilla/readability` + `defuddle` and converts to markdown
//! with `turndown` (`extract.ts:297`, `:1319-1375`), PDFs to `unpdf`
//! (`pdf-extract.ts:151-152`), repositories to `gh repo clone` or `git clone`
//! (`github-extract.ts:604,612`), YouTube transcripts to a Gemini session
//! (`youtube-extract.ts:118-120`) and video frames to `yt-dlp` + `ffmpeg`
//! (`youtube-extract.ts:158,176`, `video-extract.ts:213,226`).
//!
//! * `raw` is ported exactly: the body of a direct HTTP GET, byte for byte
//!   (`fetch-params.ts`'s "raw: return the exact textual body using direct HTTP
//!   only").
//! * `readable` is pz's own extraction: `<script>`/`<style>`/comments dropped,
//!   block elements turned into line breaks, entities decoded. It is NOT
//!   defuddle/readability: the text differs, and the parity doc says so.
//! * PDFs go through the native provider chain in `web_access_pdf.zig`.
//! * GitHub repositories use the source CLI/API/checkout chain in the native
//!   GitHub modules, with session-owned cache and process-tree cleanup.
//! * YouTube and local-video frames go through `web_access_video_frames.zig`
//!   (`yt-dlp` + `ffprobe` + `ffmpeg`) and a direct image through
//!   `pi_image.zig`'s `prepare` (Pi's `resizeImage`); both return an image part
//!   beside the text (P23/R-02). YouTube *transcripts* remain a pending backend.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const providers = @import("web_access_search.zig");
const pdf = @import("web_access_pdf.zig");
const pdf_config = @import("web_access_pdf_config.zig");
const github = @import("web_access_github.zig");
const github_issue = @import("web_access_github_issue.zig");
const media = @import("web_access_media.zig");
const video_frames = @import("web_access_video_frames.zig");
const pi_image = @import("../pi_image.zig");

const Allocator = std.mem.Allocator;

const HeadGate = struct {
    url: []const u8,
    mode: Mode,
    ctx: *const plugin.Ctx,
    arena: Allocator,
    config: ?pdf_config.Config = null,
    config_error: ?[]const u8 = null,
    out_of_memory: bool = false,
    reason: ?enum { status, disabled, size, raw_type } = null,
    is_pdf: bool = false,
    limit: usize = 5 * 1024 * 1024,
    announced: ?u64 = null,

    fn check(context: ?*anyopaque, head: plugin.Http.Head) plugin.Http.BodyAction {
        const self: *HeadGate = @ptrCast(@alignCast(context.?));
        self.is_pdf = pdf.isPdf(self.url, head.content_type orelse "");
        self.announced = head.content_length;
        // extract.ts checks non-success status before loading PDF configuration.
        if (self.mode != .raw and (head.status < 200 or head.status > 299)) {
            self.reason = .status;
            return .skip;
        }
        // PDF-only configuration cannot break an ordinary HTML/text request.
        // This synchronous callback borrows the enclosing request arena. Keep
        // allocation/config errors so the caller can report them after fetch.
        if (self.out_of_memory or self.config_error != null) return .skip;
        if (self.is_pdf and self.config == null) {
            const loaded = pdf_config.load(self.arena, self.ctx.env) catch {
                self.out_of_memory = true;
                return .skip;
            };
            switch (loaded) {
                .ok => |config| self.config = config,
                .failed => |message| {
                    self.config_error = message;
                    return .skip;
                },
            }
        }
        self.limit = if (self.is_pdf) @intFromFloat(self.config.?.max_size_mb * 1024 * 1024) else 5 * 1024 * 1024;
        self.reason = if (self.is_pdf and !self.config.?.enabled) .disabled else if ((head.content_length orelse 0) > self.limit) .size else if (self.mode == .raw and !isTextContentType(head.content_type orelse "")) .raw_type else null;
        return if (self.reason != null) .skip else .read;
    }

    fn bodyLimit(context: ?*anyopaque, _: plugin.Http.Head) usize {
        const self: *const HeadGate = @ptrCast(@alignCast(context.?));
        return self.limit;
    }
};

fn normalizedMime(alloc: Allocator, value: []const u8) Allocator.Error![]u8 {
    return std.ascii.allocLowerString(alloc, std.mem.trim(u8, value[0 .. std.mem.indexOfScalar(u8, value, ';') orelse value.len], " \t\r\n"));
}

fn isTextContentType(value: []const u8) bool {
    const mime = std.mem.trim(u8, value[0 .. std.mem.indexOfScalar(u8, value, ';') orelse value.len], " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(mime, "text/") or std.ascii.endsWithIgnoreCase(mime, "+json") or std.ascii.endsWithIgnoreCase(mime, "+xml")) return true;
    inline for (.{ "application/json", "application/ld+json", "application/xml", "application/xhtml+xml", "application/javascript", "application/x-javascript" }) |known| if (std.ascii.eqlIgnoreCase(mime, known)) return true;
    return false;
}

fn sizeError(alloc: Allocator, gate: HeadGate) Allocator.Error![]const u8 {
    if (gate.is_pdf) return std.fmt.allocPrint(alloc, "PDF exceeds configured pdf.maxSizeMB limit ({d} MB)", .{gate.config.?.max_size_mb});
    const bytes: f64 = @floatFromInt(gate.announced orelse gate.limit);
    const mb: u64 = @intFromFloat(@floor(bytes / 1024 / 1024 + 0.5));
    return std.fmt.allocPrint(alloc, "Response too large ({d}MB)", .{mb});
}

pub const Mode = enum {
    readable,
    raw,
    answer,

    pub fn parse(text: []const u8) ?Mode {
        if (std.mem.eql(u8, text, "readable")) return .readable;
        if (std.mem.eql(u8, text, "raw")) return .raw;
        if (std.mem.eql(u8, text, "answer")) return .answer;
        return null;
    }

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .readable => "readable",
            .raw => "raw",
            .answer => "answer",
        };
    }
};

/// Extraction options from extract.ts; answerModel/auth stay at the tool layer.
///
/// `timestamp` and `frames` are `extract.ts`'s own two fields
/// (`extract.ts:337-338`): `timestamp` is `"1:23:45"`, `"23:45"`, `"85"` or a
/// `"start-end"` range, `frames` the number of frames to take. They reach the
/// frame extractor in `framesPage` (R-02); every other mode ignores them.
pub const Options = struct {
    mode: Mode = .readable,
    force_clone: bool = false,
    prompt: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,
    frames: ?usize = null,
    model: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
    proxy: ?[]const u8 = null,
};

/// `FETCH_MODE_DESCRIPTIONS` (`index.ts:262-266`), the text `fetch_content`'s
/// description and `mode` parameter are built from.
pub const mode_descriptions = std.StaticStringMap([]const u8).initComptime(.{
    .{ "readable", "extract readable content as markdown" },
    .{ "raw", "return the exact textual body using direct HTTP only" },
    .{ "answer", "answer a prompt using only fetched content" },
});

/// One fetched target. `error` is set instead of `content` when the fetch or
/// the extraction failed; the text is already the package's own wording where
/// the package has one.
pub const Page = struct {
    url: []u8,
    title: []u8,
    content: []u8,
    @"error": ?[]u8,
    mime: []u8,
    status: u16 = 0,
    /// P23/R-02: the frames a video answer carries (`extract.ts:472-476`), each
    /// with its `formatSeconds` stamp, and the one picture a timestamp or a
    /// direct image URL answers with (`:649`, `:1258`). Owned here, base64 as
    /// `ExtractedContent` has it, and freed with the page.
    frames: []media.Frame = &.{},
    thumbnail: ?media.Image = null,
    /// `ExtractedContent.duration` (`extract.ts:476`): the video's length in
    /// seconds, when the extractor learned it.
    duration: ?f64 = null,
    /// Whether this page is one of the package's returns that set `mimeType`
    /// and `status`: the raw-mode text (`extract.ts:1237`) and every image
    /// return (`:1244`, `:1251`, `:1259`, `:1265`). The readable text and the
    /// PDF returns set neither (`:1275-1282`, `:1316`), so pz keeps the same
    /// presence flag instead of reporting its own bookkeeping.
    carries_meta: bool = false,

    pub fn deinit(self: Page, alloc: Allocator) void {
        alloc.free(self.url);
        alloc.free(self.title);
        alloc.free(self.content);
        if (self.@"error") |error_text| alloc.free(error_text);
        alloc.free(self.mime);
        for (self.frames) |frame| frame.deinit(alloc);
        alloc.free(self.frames);
        if (self.thumbnail) |thumbnail| thumbnail.deinit(alloc);
    }
};

pub const user_agent = "pi-web-access";

fn blank(alloc: Allocator, url: []const u8, error_text: []const u8) Allocator.Error!Page {
    return ownedPage(alloc, url, "", "", error_text, "", 0);
}

fn ownedPage(alloc: Allocator, url: []const u8, title: []const u8, content: []const u8, message: ?[]const u8, mime: []const u8, status: u16) Allocator.Error!Page {
    const owned_url = try alloc.dupe(u8, url);
    errdefer alloc.free(owned_url);
    const owned_title = try alloc.dupe(u8, title);
    errdefer alloc.free(owned_title);
    const owned_content = try alloc.dupe(u8, content);
    errdefer alloc.free(owned_content);
    const owned_message = if (message) |m| try alloc.dupe(u8, m) else null;
    errdefer if (owned_message) |m| alloc.free(m);
    return .{ .url = owned_url, .title = owned_title, .content = owned_content, .@"error" = owned_message, .mime = try alloc.dupe(u8, mime), .status = status };
}

/// The limitation text these kinds carry: the package reaches them through a
/// JavaScript library or a binary, and pz runs neither. A YouTube video is no
/// longer a dead end: `timestamp`/`frames` reaches its frames through
/// `yt-dlp` + `ffmpeg` (`extract.ts:588-649`), so the text names them.
pub fn limitation(url: []const u8) ?[]const u8 {
    if (isYouTube(url)) return "YouTube transcripts need the package's Gemini session, which pz cannot run; pass timestamp or frames to extract frames with yt-dlp + ffmpeg, or fetch the page's text instead.";
    return null;
}

pub fn isYouTube(url: []const u8) bool {
    const host = hostOf(url);
    return std.mem.eql(u8, host, "youtube.com") or std.mem.eql(u8, host, "www.youtube.com") or
        std.mem.eql(u8, host, "m.youtube.com") or std.mem.eql(u8, host, "youtu.be");
}

pub fn isPdfUrl(url: []const u8) bool {
    const path = pathOf(url);
    return std.ascii.endsWithIgnoreCase(path, ".pdf");
}

pub fn hostOf(url: []const u8) []const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return "";
    const rest = url[scheme_end + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..end];
    const at = std.mem.lastIndexOfScalar(u8, authority, '@') orelse {
        const colon = std.mem.indexOfScalar(u8, authority, ':') orelse return authority;
        return authority[0..colon];
    };
    const after = authority[at + 1 ..];
    const colon = std.mem.indexOfScalar(u8, after, ':') orelse return after;
    return after[0..colon];
}

pub fn pathOf(url: []const u8) []const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return "/";
    const rest = url[scheme_end + 3 ..];
    const start = std.mem.indexOfAny(u8, rest, "/") orelse return "/";
    return rest[start..];
}

/// Fetch one target and extract it. The page's strings belong to `alloc`.
pub fn extract(ctx: *const plugin.Ctx, alloc: Allocator, url: []const u8, options: Options) Allocator.Error!Page {
    const mode = options.mode;
    if (ctx.canceled()) return blank(alloc, url, "Aborted");
    // `extract.ts:545-681`: frames come before any HTTP request. `mode raw`
    // never reaches here (the tool refuses the combination at `index.ts:2587`),
    // and `raw` is direct HTTP only. `frames: 0` is JavaScript-falsy, so it
    // asks for no frames at all (`extract.ts:545`).
    const frames_wanted = if (options.frames) |count| count != 0 else false;
    if (mode != .raw and (frames_wanted or options.timestamp != null)) {
        // `extract.ts:545-548`: the image gate answers first, before `yt-dlp`
        // or `ffmpeg` runs, and leaves the mime type and the status unset.
        if (try imageGateText(alloc, ctx.env)) |disabled| {
            defer alloc.free(disabled);
            return blank(alloc, url, disabled);
        }
        return framesPage(ctx, alloc, url, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A process runner that cannot start a request at all is Pi's
            // spawn failure: the answer says so instead of crashing the tool.
            error.RequestUnsupported => return blank(alloc, url, "frame extraction needs a subprocess runner this run does not provide"),
        };
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (mode != .raw) {
        var local_cache: github.Cache = .{};
        defer local_cache.deinit(alloc);
        const cache = if (ctx.web_access) |store| &store.github_cache else &local_cache;
        const cache_alloc = if (ctx.web_access) |store| store.alloc else alloc;
        const issue_result = github_issue.extract(ctx, arena, url, cache) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // extract.ts ignores non-config issue/PR errors and continues HTTP.
            error.CannotConvertToPrimitive => .skipped,
        };
        if (ctx.canceled()) return blank(alloc, url, "Aborted");
        switch (issue_result) {
            .page => |value| return ownedPage(alloc, url, value.title, value.content, value.message, "", value.status),
            .skipped => {},
        }
        const result = try github.extract(ctx, arena, url, options.force_clone, cache, cache_alloc);
        if (ctx.canceled()) return blank(alloc, url, "Aborted");
        switch (result) {
            .ok => |value| return ownedPage(alloc, url, value.title, value.content, null, "", 0),
            .failed => |message| return blank(alloc, url, message),
            .skipped => {},
        }
        if (limitation(url)) |why| return blank(alloc, url, why);
    }
    var gate: HeadGate = .{ .url = url, .mode = mode, .ctx = ctx, .arena = arena };
    const http = ctx.http orelse return blank(alloc, url, "the run has no HTTP transport");
    const headers = [_]plugin.Http.Header{
        .{ .name = "User-Agent", .value = user_agent },
        .{ .name = "Accept", .value = "text/html,application/xhtml+xml,application/xml;q=0.9,text/plain;q=0.8,*/*;q=0.7" },
    };
    const reply = try http.fetch(alloc, .{
        .url = url,
        .headers = &headers,
        .max_redirects = 5,
        .max_body = pdf.max_body,
        .timeout_ms = options.timeout_ms,
        .head_policy = .{ .context = &gate, .check = HeadGate.check, .body_limit = HeadGate.bodyLimit },
    }, ctx.cancel);
    defer reply.deinit(alloc);
    if (gate.out_of_memory) return error.OutOfMemory;
    if (gate.config_error) |message| return blank(alloc, url, message);
    const response = switch (reply) {
        .failed => |failure| {
            return blank(alloc, url, failure.message);
        },
        .response => |ok| ok,
    };
    const content_type = response.content_type orelse "";
    const mime = try normalizedMime(arena, content_type);
    // Also enforce the policy for injected transports that omit the callback.
    _ = HeadGate.check(&gate, .{ .status = response.status, .status_text = response.status_text orelse "", .content_type = response.content_type, .content_length = response.content_length });
    if (gate.out_of_memory) return error.OutOfMemory;
    if (gate.config_error) |message| return blank(alloc, url, message);
    if (gate.reason) |reason| {
        const text = switch (reason) {
            .status => try std.fmt.allocPrint(arena, "HTTP {d}: {s}", .{ response.status, response.status_text orelse "" }),
            .disabled => "PDF extraction is disabled by pdf.enabled",
            .size => try sizeError(arena, gate),
            .raw_type => try std.fmt.allocPrint(arena, "Unsupported content type in raw mode: {s}", .{if (mime.len == 0) "missing" else mime}),
        };
        return ownedPage(alloc, url, "", "", text, if (reason == .disabled or reason == .raw_type) mime else "", if (reason == .status or reason == .disabled or reason == .raw_type) response.status else 0);
    }
    if (response.body_state != .complete or response.body.len > gate.limit) return blank(alloc, url, try sizeError(arena, gate));
    const final = response.final_url orelse url;
    if (mode == .raw) {
        // `extract.ts:1230-1237`: the raw body keeps the mime type and the status.
        var page = try ownedPage(alloc, final, "", response.body, null, mime, response.status);
        page.carries_meta = true;
        return page;
    }
    if (gate.is_pdf) return pdfPage(ctx, alloc, url, response.body, mode);
    if (std.ascii.startsWithIgnoreCase(mime, "image/")) return imagePage(ctx, alloc, final, response.body, mime, response.status);
    const is_html = indexOfIgnoreCase(mime, "html") != null or
        (mime.len == 0 and indexOfIgnoreCase(response.body, "<html") != null);
    const content = if (is_html) try htmlToText(arena, response.body) else response.body;
    const title = if (is_html) try titleOf(arena, response.body) else "";
    return ownedPage(alloc, final, title, content, null, mime, response.status);
}

fn pdfPage(ctx: *const plugin.Ctx, alloc: Allocator, url: []const u8, body: []const u8, mode: Mode) Allocator.Error!Page {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    switch (try pdf.extract(ctx, arena_state.allocator(), url, body)) {
        .failed => |message| return blank(alloc, url, message),
        .ok => |ok| return ownedPage(alloc, url, ok.title, if (mode == .answer) ok.content else ok.text, null, "", 0),
    }
}

// ---------------------------------------------------------------------------
// R-02: the image channel — direct images and video frames.
// ---------------------------------------------------------------------------

/// The frame extractor's failures: the allocator, and a `pi_proc` runner that
/// cannot start a request at all (`RequestUnsupported`, the legacy runner).
const FrameError = Allocator.Error || error{RequestUnsupported};

/// `feature-config.ts` `isImageEnabled()` / `imageGateError()`: the
/// `image.enabled` key of the run's `web-search.json` (`utils.ts:12-40`), on
/// unless it is literally `false` (`image?.enabled !== false`), and a file that
/// cannot be read or parsed is the error `imageGateError` catches and answers.
/// A null answer means images may attach; the returned text is the package's
/// `"Image fetching is disabled by image.enabled"`.
fn imageGateError(arena: Allocator, env: plugin.Env) Allocator.Error!?[]const u8 {
    const path = try providers.configPath(arena, env);
    const file = iog.openFile(std.Io.Dir.cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return try std.fmt.allocPrint(arena, "Failed to parse {s}: {s}", .{ path, @errorName(err) }),
    };
    defer iog.close(file);
    const text = iog.readFileAllocHandle(arena, file, 1 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(arena, "Failed to parse {s}: {s}", .{ path, @errorName(err) }),
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(arena, "Failed to parse {s}: {s}", .{ path, @errorName(err) }),
    };
    if (parsed != .object) return null;
    const image = parsed.object.get("image") orelse return null;
    if (image != .object) return null;
    const enabled = image.object.get("enabled") orelse return null;
    // `!== false`: only the JSON literal `false` turns images off.
    if (enabled == .bool and !enabled.bool) return "Image fetching is disabled by image.enabled";
    return null;
}

/// `imageGateError` over a scratch arena: the answer is copied into `alloc`
/// only when the gate closes, so the arena can be freed here.
fn imageGateText(alloc: Allocator, env: plugin.Env) Allocator.Error!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const message = try imageGateError(arena_state.allocator(), env) orelse return null;
    return try alloc.dupe(u8, message);
}

/// The mime types Pi sends inline (`extract.ts:70` `SUPPORTED_IMAGE_TYPES`:
/// `["image/png", "image/jpeg", "image/webp", "image/gif"]`, and
/// `pi_image.isInlineMime` has the same four).
fn isSupportedImage(mime: []const u8) bool {
    inline for (.{ "image/png", "image/jpeg", "image/webp", "image/gif" }) |known| {
        if (std.ascii.eqlIgnoreCase(mime, known)) return true;
    }
    return false;
}

/// The last path segment of an image URL, the title the package gives a direct
/// image: `new URL(response.url || url).pathname.split("/").pop() || url`
/// (`extract.ts:1252`).
fn lastPathSegment(url: []const u8) []const u8 {
    const path = pathOf(url);
    const end = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
    const trimmed = std.mem.trimEnd(u8, path[0..end], "/");
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

/// `extract.ts:1240-1266`: a supported image is resized by Pi's `resizeImage`
/// (`pi_image.zig` `prepare`, the same 2000-pixel box and 4.5 MiB payload) and
/// comes back as one image part with `Image fetched (W×H, mime)`. An image mime
/// Pi does not inline is `Unsupported content type: <mime>` (`:1297-1304`), and
/// a picture the reader cannot decode is `Could not decode image: <mime>`
/// (`:1251`).
///
/// The `image.enabled` gate is `extract.ts:1241-1245`: a supported image whose
/// file says `{"image":{"enabled":false}}` answers the gate's own text, with the
/// mime type and the status the response had, and never a picture.
fn imagePage(ctx: *const plugin.Ctx, alloc: Allocator, url: []const u8, body: []const u8, mime: []const u8, status: u16) Allocator.Error!Page {
    if (!isSupportedImage(mime)) {
        return ownedPage(alloc, url, "", "", try std.fmt.allocPrint(alloc, "Unsupported content type: {s}", .{mime}), mime, status);
    }
    if (try imageGateText(alloc, ctx.env)) |disabled| {
        defer alloc.free(disabled);
        return ownedPage(alloc, url, "", "", disabled, mime, status);
    }
    // `resizeImage(bytes, mimeType, { maxWidth: 2000, maxHeight: 2000 })`:
    // `pi_image.Options`' defaults are those two edges and Pi's payload limit.
    // The PNG writer's `WriteFailed` is an allocation the writer could not make.
    const outcome = pi_image.prepare(alloc, mime, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.OutOfMemory,
    };
    var prepared = switch (outcome) {
        .ok => |value| value,
        .failed => return ownedPage(alloc, url, "", "", try std.fmt.allocPrint(alloc, "Could not decode image: {s}", .{mime}), mime, status),
    };
    defer prepared.deinit(alloc);
    const encoder = std.base64.standard.Encoder;
    const data = try alloc.alloc(u8, encoder.calcSize(prepared.data.len));
    errdefer alloc.free(data);
    _ = encoder.encode(data, prepared.data);
    const mime_copy = try alloc.dupe(u8, prepared.mime_type);
    errdefer alloc.free(mime_copy);
    const content = try std.fmt.allocPrint(alloc, "Image fetched ({d}×{d}, {s})", .{ prepared.width, prepared.height, prepared.mime_type });
    var page = Page{
        .url = try alloc.dupe(u8, url),
        .title = try alloc.dupe(u8, lastPathSegment(url)),
        .content = content,
        .@"error" = null,
        .mime = try alloc.dupe(u8, prepared.mime_type),
        .status = status,
        .thumbnail = .{ .data = data, .mime = mime_copy },
        .carries_meta = true,
    };
    errdefer page.deinit(alloc);
    return page;
}

/// `Number(text)` for the four forms `parseTimestamp` sees. `Number("")` is 0
/// and a blank-padded number is itself; `Infinity`/`NaN` are not numbers here.
fn jsNumber(text: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
    if (trimmed.len == 0) return 0;
    if (std.ascii.startsWithIgnoreCase(trimmed, "inf") or std.ascii.startsWithIgnoreCase(trimmed, "+inf")) return null;
    if (std.ascii.startsWithIgnoreCase(trimmed, "nan") or std.ascii.startsWithIgnoreCase(trimmed, "+nan")) return null;
    const value = std.fmt.parseFloat(f64, trimmed) catch return null;
    return if (std.math.isNan(value)) null else value;
}

/// `parseTimestamp` (`extract.ts:422-430`): a non-negative number of seconds,
/// or `H:MM:SS` / `MM:SS`, floored.
pub fn parseTimestamp(ts: []const u8) ?f64 {
    if (jsNumber(ts)) |number| {
        if (number >= 0) return @floor(number);
    }
    var parts = [_]f64{ 0, 0, 0 };
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, ts, ':');
    while (it.next()) |part| {
        if (count == parts.len) return null;
        const number = jsNumber(part) orelse return null;
        if (!(number >= 0)) return null;
        parts[count] = number;
        count += 1;
    }
    return switch (count) {
        3 => @floor(parts[0] * 3600 + parts[1] * 60 + parts[2]),
        2 => @floor(parts[0] * 60 + parts[1]),
        else => null,
    };
}

/// `TimestampSpec` (`extract.ts:432-442`): a single second, or a range. The
/// dash search starts at the second character, so a negative number is not a
/// range.
pub const TimestampSpec = union(enum) {
    single: f64,
    range: struct { start: f64, end: f64 },
};

pub fn parseTimestampSpec(ts: []const u8) ?TimestampSpec {
    if (ts.len > 1) {
        if (std.mem.indexOfScalarPos(u8, ts, 1, '-')) |dash| {
            const start = parseTimestamp(ts[0..dash]);
            const end = parseTimestamp(ts[dash + 1 ..]);
            if (start != null and end != null and end.? > start.?) return .{ .range = .{ .start = start.?, .end = end.? } };
        }
    }
    const seconds = parseTimestamp(ts) orelse return null;
    return .{ .single = seconds };
}

/// `DEFAULT_RANGE_FRAMES`/`MIN_FRAME_INTERVAL` (`extract.ts:445-446`).
pub const default_range_frames: usize = 6;
pub const min_frame_interval: f64 = 5;

/// `computeRangeTimestamps` (`extract.ts:448-459`), rounded the way
/// `Math.round` rounds.
pub fn computeRangeTimestamps(alloc: Allocator, start: f64, end: f64, max_frames: usize) Allocator.Error![]f64 {
    const count = if (max_frames == 0) 1 else max_frames;
    if (count <= 1) {
        const only = try alloc.alloc(f64, 1);
        only[0] = start;
        return only;
    }
    const ideal = (end - start) / @as(f64, @floatFromInt(count - 1));
    var list: std.ArrayList(f64) = .empty;
    errdefer list.deinit(alloc);
    if (ideal < min_frame_interval) {
        var at = start;
        while (at <= end and list.items.len < count) : (at += min_frame_interval) try list.append(alloc, at);
        return list.toOwnedSlice(alloc);
    }
    try list.ensureTotalCapacity(alloc, count);
    for (0..count) |i| {
        const offset = @as(f64, @floatFromInt(i)) * ideal;
        list.appendAssumeCapacity(@floor(start + offset + 0.5));
    }
    return list.toOwnedSlice(alloc);
}

/// `YOUTUBE_REGEX` (`youtube-extract.ts:21-22`): the eleven-character id of a
/// `watch?v=`, `shorts/`, `live/`, `embed/`, `v/` or `youtu.be/` URL. A
/// `/playlist` URL is not a video.
pub fn youtubeVideoId(url: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, pathOf(url), "/playlist")) return null;
    const markers = [_][]const u8{ "youtube.com/watch?", "youtube.com/shorts/", "youtube.com/live/", "youtube.com/embed/", "youtube.com/v/", "youtu.be/" };
    for (markers) |marker| {
        const at = std.mem.indexOf(u8, url, marker) orelse continue;
        var rest = url[at + marker.len ..];
        // `watch?.*v=`: the id follows the query's `v=`.
        if (std.mem.eql(u8, marker, "youtube.com/watch?")) {
            const v = std.mem.indexOf(u8, rest, "v=") orelse continue;
            rest = rest[v + 2 ..];
        }
        if (rest.len < 11) continue;
        var valid = true;
        for (rest[0..11]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
                valid = false;
                break;
            }
        }
        if (valid) return rest[0..11];
    }
    return null;
}

/// `VIDEO_EXTENSIONS` (`video-extract.ts:22-32`) - the extensions
/// `isVideoFile` accepts, which is the test for a local video path.
const video_extensions = [_][]const u8{ ".mp4", ".mov", ".webm", ".avi", ".mpeg", ".mpg", ".wmv", ".flv", ".3gp", ".3gpp" };

/// `isVideoFile` (`video-extract.ts:103-135`): a path that names a local video
/// file. The borrowed slice is the path the frames extractor runs `ffmpeg` on;
/// `file://` loses its scheme, and a relative path stays relative to the run's
/// cwd, which is what the package's `resolve` does too.
pub fn localVideoPath(alloc: Allocator, url: []const u8) Allocator.Error!?[]u8 {
    const is_path = std.mem.startsWith(u8, url, "/") or std.mem.startsWith(u8, url, "./") or
        std.mem.startsWith(u8, url, "../") or std.mem.startsWith(u8, url, "file://");
    if (!is_path) return null;
    const path = if (std.mem.startsWith(u8, url, "file://")) url["file://".len..] else url;
    var known = false;
    for (video_extensions) |extension| {
        if (std.ascii.endsWithIgnoreCase(path, extension)) {
            known = true;
            break;
        }
    }
    if (!known) return null;
    // `statSync(absolutePath)` and `stat.isFile()` (`video-extract.ts:127-132`).
    const stat = @import("iog").statFile(std.Io.Dir.cwd(), path) catch return null;
    if (stat.kind != .file) return null;
    return try alloc.dupe(u8, path);
}

/// `buildFrameResult` (`extract.ts:463-477`): the frames with their stamps, or
/// the extractor's one error and the `(0/requested)` title.
fn framePage(alloc: Allocator, url: []const u8, label: []const u8, requested: usize, frames: []media.Frame, duration: ?f64, failure: ?[]const u8) Allocator.Error!Page {
    if (frames.len == 0) {
        const message = failure orelse "Frame extraction failed";
        return ownedPage(alloc, url, try std.fmt.allocPrint(alloc, "Frames {s} (0/{d})", .{ label, requested }), "", message, "", 0);
    }
    var page = Page{
        .url = try alloc.dupe(u8, url),
        .title = try std.fmt.allocPrint(alloc, "Frames {s} ({d}/{d})", .{ label, frames.len, requested }),
        .content = try std.fmt.allocPrint(alloc, "{d} frames extracted from {s}", .{ frames.len, label }),
        .@"error" = null,
        .mime = try alloc.dupe(u8, ""),
        .status = 0,
        .frames = frames,
        .duration = duration,
    };
    errdefer page.deinit(alloc);
    return page;
}

/// The frames of a YouTube video or a local video file for the timestamps the
/// spec names (`extract.ts:549-681`), with `frames` alone sampling the whole
/// duration. Each extractor keeps the frames it got and the first error it saw;
/// a run with no frame at all is that error (`youtube-extract.ts:249-260`).
fn videoFrames(
    ctx: *const plugin.Ctx,
    alloc: Allocator,
    url: []const u8,
    youtube_id: ?[]const u8,
    stream: ?video_frames.StreamInfo,
    path: ?[]const u8,
    stamps: []const f64,
    requested: usize,
    label: []const u8,
    duration: ?f64,
) FrameError!Page {
    const a = ctx.alloc;
    if (youtube_id) |id| {
        const result = try video_frames.youtubeFrames(ctx, id, stamps, stream);
        defer result.deinit(a);
        if (result.frames.len == 0) return framePage(alloc, url, label, requested, try alloc.alloc(media.Frame, 0), result.duration orelse duration, result.message);
        const copied = try alloc.alloc(media.Frame, result.frames.len);
        var filled: usize = 0;
        errdefer {
            for (copied[0..filled]) |frame| frame.deinit(alloc);
            alloc.free(copied);
        }
        for (copied, result.frames) |*out, frame| {
            out.* = .{
                .image = .{ .data = try alloc.dupe(u8, frame.image.data), .mime = try alloc.dupe(u8, frame.image.mime) },
                .timestamp = try alloc.dupe(u8, frame.timestamp),
            };
            filled += 1;
        }
        return framePage(alloc, url, label, requested, copied, result.duration orelse duration, result.message);
    }
    const file = path orelse return blank(alloc, url, "Frame extraction only works with YouTube and local video files");
    var list: std.ArrayList(media.Frame) = .empty;
    errdefer {
        for (list.items) |frame| frame.deinit(alloc);
        list.deinit(alloc);
    }
    var first_error: ?[]u8 = null;
    defer if (first_error) |text| alloc.free(text);
    for (stamps) |seconds| {
        const frame = try video_frames.localFrame(ctx, file, seconds);
        switch (frame) {
            .failed => |message| {
                defer a.free(message);
                if (first_error == null) first_error = try alloc.dupe(u8, message);
            },
            .ok => |image| {
                defer image.deinit(a);
                const stamp = try video_frames.formatSeconds(alloc, seconds);
                errdefer alloc.free(stamp);
                const data = try alloc.dupe(u8, image.data);
                errdefer alloc.free(data);
                const mime = try alloc.dupe(u8, image.mime);
                errdefer alloc.free(mime);
                try list.append(alloc, .{ .image = .{ .data = data, .mime = mime }, .timestamp = stamp });
            },
        }
    }
    const owned = try list.toOwnedSlice(alloc);
    return framePage(alloc, url, label, requested, owned, duration, if (owned.len == 0) first_error else null);
}

/// The timestamps to sample between `start` and `end` (`extract.ts:622-624`):
/// the requested count, or `DEFAULT_RANGE_FRAMES` when `frames` is absent.
fn rangeStamps(alloc: Allocator, start: f64, end: f64, count: ?usize) Allocator.Error![]f64 {
    return computeRangeTimestamps(alloc, start, end, count orelse default_range_frames);
}

/// `extractContent`'s frame branches (`extract.ts:545-681`).
fn framesPage(ctx: *const plugin.Ctx, alloc: Allocator, url: []const u8, options: Options) FrameError!Page {
    const a = ctx.alloc;
    const youtube_id = youtubeVideoId(url);
    // `getYouTubeStreamInfo` runs once per call (`extract.ts:552`, `:604`) and
    // its `streamUrl`/`duration` are what the frames come from.
    var info: ?video_frames.InfoOutcome = null;
    defer if (info) |value| value.deinit(a);
    if (youtube_id != null) info = try video_frames.youtubeInfo(ctx, youtube_id.?);
    const stream: ?video_frames.StreamInfo = if (info) |value| switch (value) {
        .ok => |ok| ok,
        .failed => null,
    } else null;
    const stream_error: ?[]const u8 = if (info) |value| switch (value) {
        .ok => null,
        .failed => |message| message,
    } else null;
    const duration: ?f64 = if (stream) |value| value.duration else null;
    // `frames: 0` is falsy in JavaScript, where the package tests
    // `if (frameCount)` (`extract.ts:599`, `:622`) — it asks for no run.
    const frame_count: ?usize = if (options.frames) |count| (if (count == 0) null else count) else null;

    if (options.timestamp == null) {
        // `frames` alone (`extract.ts:550-583`): sample the whole duration.
        const count = frame_count orelse 1;
        if (youtube_id != null) {
            const seconds = duration orelse return ownedPage(alloc, url, "Frames", "", stream_error.?, "", 0);
            const total = @floor(seconds);
            const stamps = try computeRangeTimestamps(a, 0, total, count);
            defer a.free(stamps);
            const label = try formatLabel(a, 0, total);
            defer a.free(label);
            return videoFrames(ctx, alloc, url, youtube_id, stream, null, stamps, count, label, seconds);
        }
        if (try localVideoPath(a, url)) |path| {
            defer a.free(path);
            const total = switch (try video_frames.localDuration(ctx, path)) {
                .seconds => |seconds| @floor(seconds),
                .failed => |message| {
                    defer a.free(message);
                    return ownedPage(alloc, url, "Frames", "", try alloc.dupe(u8, message), "", 0);
                },
            };
            const stamps = try computeRangeTimestamps(a, 0, total, count);
            defer a.free(stamps);
            const label = try formatLabel(a, 0, total);
            defer a.free(label);
            return videoFrames(ctx, alloc, url, null, null, path, stamps, count, label, total);
        }
        return blank(alloc, url, "Frame extraction only works with YouTube and local video files");
    }

    const raw = options.timestamp.?;
    const spec = parseTimestampSpec(raw) orelse {
        return ownedPage(alloc, url, "", "", try std.fmt.allocPrint(alloc, "Invalid timestamp format: \"{s}\". Use \"H:MM:SS\", \"MM:SS\", \"85\", or \"start-end\".", .{raw}), "", 0);
    };
    const count = frame_count;
    switch (spec) {
        .range => |range| {
            const label = try formatLabel(a, range.start, range.end);
            defer a.free(label);
            if (youtube_id != null) {
                if (stream_error) |message| return ownedPage(alloc, url, try std.fmt.allocPrint(a, "Frames {s}", .{label}), "", message, "", 0);
                if (duration) |seconds| {
                    if (range.end > seconds) {
                        const error_text = try exceedsText(a, range.end, seconds);
                        defer a.free(error_text);
                        return ownedPage(alloc, url, try std.fmt.allocPrint(a, "Frames {s}", .{label}), "", error_text, "", 0);
                    }
                }
                const stamps = try rangeStamps(a, range.start, range.end, count);
                defer a.free(stamps);
                return videoFrames(ctx, alloc, url, youtube_id, stream, null, stamps, count orelse stamps.len, label, duration);
            }
            if (try localVideoPath(a, url)) |path| {
                defer a.free(path);
                const stamps = try rangeStamps(a, range.start, range.end, count);
                defer a.free(stamps);
                return videoFrames(ctx, alloc, url, null, null, path, stamps, count orelse stamps.len, label, null);
            }
            return blank(alloc, url, "Timestamp extraction only works with YouTube and local video files");
        },
        .single => |seconds| {
            if (count) |requested| {
                const end = seconds + @as(f64, @floatFromInt(requested - 1)) * min_frame_interval;
                const label = try formatLabel(a, seconds, end);
                defer a.free(label);
                if (youtube_id != null) {
                    if (stream_error) |message| return ownedPage(alloc, url, try std.fmt.allocPrint(a, "Frames {s}", .{label}), "", message, "", 0);
                    if (duration) |total| {
                        if (end > total) {
                            const error_text = try exceedsText(a, end, total);
                            defer a.free(error_text);
                            return ownedPage(alloc, url, try std.fmt.allocPrint(a, "Frames {s}", .{label}), "", error_text, "", 0);
                        }
                    }
                    const stamps = try computeRangeTimestamps(a, seconds, end, requested);
                    defer a.free(stamps);
                    return videoFrames(ctx, alloc, url, youtube_id, stream, null, stamps, requested, label, duration);
                }
                if (try localVideoPath(a, url)) |path| {
                    defer a.free(path);
                    const stamps = try computeRangeTimestamps(a, seconds, end, requested);
                    defer a.free(stamps);
                    return videoFrames(ctx, alloc, url, null, null, path, stamps, requested, label, null);
                }
                return blank(alloc, url, "Timestamp extraction only works with YouTube and local video files");
            }
            const title = try std.fmt.allocPrint(a, "Frame at {s}", .{raw});
            defer a.free(title);
            if (youtube_id != null) {
                if (stream_error) |message| return ownedPage(alloc, url, title, "", message, "", 0);
                if (duration) |total| {
                    if (seconds > total) {
                        const error_text = try exceedsText(a, seconds, total);
                        defer a.free(error_text);
                        return ownedPage(alloc, url, title, "", error_text, "", 0);
                    }
                }
                return singleFrame(ctx, alloc, url, youtube_id, null, seconds, raw);
            }
            if (try localVideoPath(a, url)) |path| {
                defer a.free(path);
                return singleFrame(ctx, alloc, url, null, path, seconds, raw);
            }
            return blank(alloc, url, "Timestamp extraction only works with YouTube and local video files");
        },
    }
}

/// `formatSeconds(start)-formatSeconds(end)`, the label `buildFrameResult`
/// titles and describes a run of frames with (`extract.ts:565`, `:571`).
fn formatLabel(alloc: Allocator, start: f64, end: f64) Allocator.Error![]u8 {
    const from = try video_frames.formatSeconds(alloc, start);
    defer alloc.free(from);
    const to = try video_frames.formatSeconds(alloc, end);
    defer alloc.free(to);
    return std.fmt.allocPrint(alloc, "{s}-{s}", .{ from, to });
}

/// `Timestamp ${formatSeconds(end)} exceeds video duration
/// (${formatSeconds(Math.floor(duration))})` (`extract.ts:619`).
fn exceedsText(alloc: Allocator, end: f64, duration: f64) Allocator.Error![]u8 {
    const stamp = try video_frames.formatSeconds(alloc, end);
    defer alloc.free(stamp);
    const total = try video_frames.formatSeconds(alloc, @floor(duration));
    defer alloc.free(total);
    return std.fmt.allocPrint(alloc, "Timestamp {s} exceeds video duration ({s})", .{ stamp, total });
}

/// One frame as the package's `thumbnail` (`extract.ts:645-649`): the picture
/// and `Video frame at <raw>`, or the extractor's error.
fn singleFrame(
    ctx: *const plugin.Ctx,
    alloc: Allocator,
    url: []const u8,
    youtube_id: ?[]const u8,
    path: ?[]const u8,
    seconds: f64,
    raw: []const u8,
) FrameError!Page {
    const title = try std.fmt.allocPrint(alloc, "Frame at {s}", .{raw});
    defer alloc.free(title);
    const frame = if (youtube_id) |id|
        try video_frames.youtubeFrame(ctx, id, seconds, null)
    else
        try video_frames.localFrame(ctx, path.?, seconds);
    switch (frame) {
        .failed => |message| {
            defer ctx.alloc.free(message);
            return ownedPage(alloc, url, title, "", try alloc.dupe(u8, message), "", 0);
        },
        .ok => |image| {
            defer image.deinit(ctx.alloc);
            const mime = try alloc.dupe(u8, image.mime);
            errdefer alloc.free(mime);
            var page = Page{
                .url = try alloc.dupe(u8, url),
                .title = try alloc.dupe(u8, title),
                .content = try std.fmt.allocPrint(alloc, "Video frame at {s}", .{raw}),
                .@"error" = null,
                .mime = try alloc.dupe(u8, image.mime),
                .status = 0,
                .thumbnail = .{
                    .data = try alloc.dupe(u8, image.data),
                    .mime = mime,
                },
            };
            errdefer page.deinit(alloc);
            return page;
        },
    }
}


/// The first `<title>` of a document, entities decoded and whitespace folded.
fn titleOf(alloc: Allocator, html: []const u8) Allocator.Error![]u8 {
    const open = indexOfIgnoreCase(html, "<title") orelse return alloc.dupe(u8, "");
    const after = std.mem.indexOfScalarPos(u8, html, open, '>') orelse return alloc.dupe(u8, "");
    const close = indexOfIgnoreCase(html[after..], "</title>") orelse return alloc.dupe(u8, "");
    return decodeEntities(alloc, std.mem.trim(u8, html[after + 1 .. after + close], " \t\r\n"));
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// pz's own readable extraction: the text a page carries once the parts a
/// browser never shows are gone. Not defuddle/readability — the package's
/// markdown differs.
pub fn htmlToText(alloc: Allocator, html: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < html.len) {
        if (html[i] == '<') {
            if (startsWithIgnoreCase(html[i..], "<!--")) {
                i = skipPast(html, i, "-->");
                continue;
            }
            if (startsWithIgnoreCase(html[i..], "<script") or startsWithIgnoreCase(html[i..], "<style") or
                startsWithIgnoreCase(html[i..], "<noscript") or startsWithIgnoreCase(html[i..], "<template"))
            {
                const closing = if (startsWithIgnoreCase(html[i..], "<script")) "</script>" else if (startsWithIgnoreCase(html[i..], "<style")) "</style>" else if (startsWithIgnoreCase(html[i..], "<noscript")) "</noscript>" else "</template>";
                i = skipPast(html, i, closing);
                continue;
            }
            const name_start = i + 1;
            var name_end = name_start;
            while (name_end < html.len and (std.ascii.isAlphanumeric(html[name_end]) or html[name_end] == '/')) name_end += 1;
            const tag = html[name_start..name_end];
            if (isBlockTag(tag)) try out.append(alloc, '\n');
            const end = std.mem.indexOfScalarPos(u8, html, i, '>') orelse html.len;
            i = end + 1;
            continue;
        }
        try out.append(alloc, html[i]);
        i += 1;
    }
    const decoded = try decodeEntities(alloc, out.items);
    defer alloc.free(decoded);
    return collapse(alloc, decoded);
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn skipPast(haystack: []const u8, from: usize, needle: []const u8) usize {
    const at = indexOfIgnoreCase(haystack[from..], needle) orelse return haystack.len;
    return from + at + needle.len;
}

fn isBlockTag(tag: []const u8) bool {
    const block = [_][]const u8{ "p", "/p", "div", "/div", "br", "br/", "li", "/li", "tr", "/tr", "h1", "/h1", "h2", "/h2", "h3", "/h3", "h4", "/h4", "h5", "/h5", "h6", "/h6", "section", "/section", "article", "/article", "header", "/header", "footer", "/footer", "blockquote", "/blockquote", "pre", "/pre", "table", "/table", "ul", "/ul", "ol", "/ol", "hr", "hr/" };
    for (block) |name| if (std.ascii.eqlIgnoreCase(tag, name)) return true;
    return false;
}

/// The HTML entities the package's `turndown` output decodes, as text.
fn decodeEntities(alloc: Allocator, html: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < html.len) {
        if (html[i] != '&') {
            try out.append(alloc, html[i]);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, html, i, ';') orelse {
            try out.append(alloc, '&');
            i += 1;
            continue;
        };
        const entity = html[i + 1 .. semi];
        if (std.mem.eql(u8, entity, "amp")) {
            try out.append(alloc, '&');
        } else if (std.mem.eql(u8, entity, "lt")) {
            try out.append(alloc, '<');
        } else if (std.mem.eql(u8, entity, "gt")) {
            try out.append(alloc, '>');
        } else if (std.mem.eql(u8, entity, "quot")) {
            try out.append(alloc, '"');
        } else if (std.mem.eql(u8, entity, "apos") or std.mem.eql(u8, entity, "#39")) {
            try out.append(alloc, '\'');
        } else if (std.mem.eql(u8, entity, "nbsp")) {
            try out.append(alloc, ' ');
        } else if (entity.len > 1 and entity[0] == '#') {
            const code = if (entity[1] == 'x' or entity[1] == 'X')
                std.fmt.parseInt(u21, entity[2..], 16) catch 0
            else
                std.fmt.parseInt(u21, entity[1..], 10) catch 0;
            if (code == 0) {
                try out.append(alloc, '&');
                i += 1;
                continue;
            }
            var buf: [4]u8 = undefined;
            const encoded_len = std.unicode.utf8Encode(code, &buf) catch {
                try out.append(alloc, '?');
                i = semi + 1;
                continue;
            };
            try out.appendSlice(alloc, buf[0..encoded_len]);
        } else {
            // An entity pz does not know stays as it was written.
            try out.appendSlice(alloc, html[i .. semi + 1]);
        }
        i = semi + 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Collapse runs of blank lines and trailing spaces, as a text renderer would.
fn collapse(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var blank_run: usize = 0;
    for (text) |c| {
        if (c == '\n') {
            blank_run += 1;
            if (blank_run > 2) continue;
        } else if (c == ' ' or c == '\t' or c == '\r') {
            // A run of spaces inside a line collapses to one.
            if (out.items.len != 0 and out.items[out.items.len - 1] == ' ') continue;
            if (c == '\r') continue;
            try out.append(alloc, ' ');
            continue;
        } else {
            blank_run = 0;
        }
        try out.append(alloc, c);
    }
    const trimmed = std.mem.trim(u8, out.items, " \n");
    return alloc.dupe(u8, trimmed);
}
