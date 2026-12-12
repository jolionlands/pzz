//! `@file` arguments: the collector and the expander.
//!
//! pi lets a command line name a file with `@path`, and the file's *content*
//! goes into the message: a text file is inlined, an image is attached as an
//! image part. Pi-profile expansion uses Pi's `<file>` references and leaves
//! prompt text raw; native expansion keeps its trust wrappers and @token scan.
//! Both still retain pz's path wall and resource bounds in this slice:
//!
//!  * every read goes through `path_guard`, so an `@` cannot name a file
//!    outside the workspace and cannot name a link that points out of it;
//!  * read failures and exceeded limits stop the run; Pi's recognized image
//!    headers without dimensions instead emit its image-omission reference;
//!  * nothing is truncated. A file that does not fit is refused, not cut.
//! A Pi-profile `@file` picture goes through Pi's two stages, in Pi's order.
//! `cli/file-processor.js` is the first: it runs with
//! `{ autoResizeImages: false }` (`dist/main.js`), so the picture is attached
//! with the file's own bytes and the `<file name="...">` reference is empty.
//! `AgentSession._normalizePromptImages` is the second: it resizes every
//! attached picture (`core/tools/pi_image.zig`, the same code the `read` tool
//! walks), and the hints it returns - Pi's dimension note, or the omission
//! text of a picture the resize cannot make fit - are appended to the END of
//! the prompt text, joined by a blank line. `normalizePromptImages` is that
//! second stage; the interactive path runs it over the pictures the user
//! pasted, so both paths send one message. Native expansion keeps pz's own
//! refusal of an oversized picture and its trust wrappers.

const std = @import("std");
const iog = @import("iog");
const prov_api = @import("../core/providers/api.zig");
const path_guard = @import("../core/tools/path_guard.zig");
const utf8 = @import("../core/utf8.zig");
const pi_exec = @import("../core/tools/pi_exec.zig");
const pi_image = @import("../core/tools/pi_image.zig");
const pi_read = @import("../core/tools/read.zig");

/// The largest text file that is inlined into a message.
pub const max_text_bytes: usize = 1024 * 1024;

/// The largest base64 payload of an image part.
///
/// pi's `maxBytes`: 4.5 MB of base64, which stays below the 5 MB request
/// limit of the providers that take an inline image.
pub const max_image_base64_bytes: usize = 4_718_592;

/// The largest raw image that is attached in native mode.
///
/// The base64 payload is four thirds of the raw bytes, so the raw bytes are
/// capped where the payload still fits under `max_image_base64_bytes`.
pub const max_image_bytes: usize = ((max_image_base64_bytes - 1) / 4) * 3;

/// The largest file a Pi-profile `@file` reads: a memory floor, not a scale.
///
/// Pi has no size limit at all here: `cli/file-processor.js` does
/// `const content = await readFile(absolutePath)` and hands the whole file to
/// `processImage`, which resizes a picture that is too big for the model. pz
/// has to hold the file in memory, so the ceiling stays as a floor - 64 MiB,
/// four times `max_image_bytes` - and a file over it fails with
/// `error.FileTooLarge` and a message that names the file and the ceiling
/// (`refusalText`). Native mode keeps `max_image_bytes`.
pub const pi_max_file_bytes: usize = 64 * 1024 * 1024;

/// A file that a read refused for size, so the caller can name it and the
/// ceiling it passed. A Zig error carries no payload; `ExpandOpts.refused`
/// is the out-parameter that gives the message its file name.
///
/// The path is a copy in the value itself, because the expansion frees the
/// label it names a file by when it returns an error.
pub const Refused = struct {
    path_buf: [4096]u8 = @splat(0),
    path_len: usize = 0,
    /// The size of the file on disk.
    size: u64 = 0,
    /// The ceiling the read refused it at, zero when nothing was refused.
    ceiling: usize = 0,

    /// The path as the file was named, or the tail of it when the name does
    /// not fit: the file name is what the message has to carry.
    pub fn path(self: *const Refused) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Record the name of the refused file.
    pub fn setPath(self: *Refused, path_text: []const u8) void {
        const n = @min(path_text.len, self.path_buf.len);
        @memcpy(self.path_buf[0..n], path_text[path_text.len - n ..]);
        self.path_len = n;
    }
};

/// The message of a refusal: the file, its size and the ceiling it passed.
pub fn refusalText(alloc: std.mem.Allocator, refused: Refused) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "pz: {s} is {d} bytes, over the {d} MiB ({d} byte) ceiling pz reads for a @file in a Pi-profile run",
        .{ refused.path(), refused.size, refused.ceiling / (1024 * 1024), refused.ceiling },
    );
}

/// The largest pixel dimension of an attached image, in either direction.
pub const max_image_dimension: u32 = 2000;

/// The JPEG quality ladder pi walks when a JPEG has to shrink.
///
/// pi re-encodes a JPEG at 80, then 85, 70, 55 and 40, and takes the first
/// that fits the payload limit. The ladder runs in `pi_image.qualitySteps`,
/// which the `read` tool and now a Pi-profile `@file` picture walk; this
/// constant names it for the `@file` path.
pub const jpeg_quality_ladder = [_]u8{ 80, 85, 70, 55, 40 };

/// The bytes that are read to sniff the type of a file.
pub const sniff_bytes: usize = 4100;

/// The failures of the `@file` reader.
///
/// The `path_guard` errors are not repeated here: a file outside the
/// workspace fails with the same error the file tools return.
pub const Err = error{
    /// The `@` was not followed by a path.
    EmptyFilePath,
    /// The file is larger than the cap of its kind.
    FileTooLarge,
    /// The image is over the pixel limit (native mode; a Pi-profile picture is
    /// resized instead).
    ImageTooLarge,
    /// The base64 payload of the image is over the limit (native mode; a
    /// Pi-profile picture is resized instead).
    ImagePayloadTooLarge,
    /// Pi requires conversion before this format can be sent inline.
    ImageConversionUnsupported,
};

/// The size of an image, in pixels.
pub const Dimensions = struct {
    width: u32,
    height: u32,
};

/// One file read through `path_guard`.
pub const Loaded = struct {
    /// The text of the file, when the file is not an image.
    text: ?[]u8 = null,
    /// The image, when the file is an image.
    image: ?prov_api.ImagePart = null,
    /// A borrowed, static Pi image-omission notice, not a text-file body.
    notice: ?[]const u8 = null,

    /// The text Pi puts inside the `<file name="...">` reference.
    ///
    /// `processFileArguments` runs with `autoResizeImages: false` (`main.js`),
    /// so a supported picture has no hints there and the reference is empty;
    /// the one notice that is left is pz's own admission rule (a picture whose
    /// header has no dimensions). Pi's dimension note never appears here: it is
    /// appended to the prompt text by `normalizePromptImages`.
    pub fn referenceText(self: *const Loaded) []const u8 {
        return self.notice orelse "";
    }

    pub fn deinit(self: *Loaded, alloc: std.mem.Allocator) void {
        if (self.text) |t| alloc.free(t);
        if (self.image) |img| {
            alloc.free(img.mime_type);
            alloc.free(img.data);
        }
        self.* = undefined;
    }
};

/// The content one turn sends: the text and the image parts.
pub const Content = struct {
    text: []u8,
    images: []prov_api.ImagePart,

    pub fn deinit(self: *Content, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        for (self.images) |img| {
            alloc.free(img.mime_type);
            alloc.free(img.data);
        }
        alloc.free(self.images);
        self.* = undefined;
    }

    /// Add one image to the content.
    ///
    /// The part is copied: the caller keeps its own copy, and the content
    /// owns the one that goes with the message. A picture that is pasted and
    /// a picture that an `@file` names end up in the same place this way.
    pub fn appendImage(self: *Content, alloc: std.mem.Allocator, part: prov_api.ImagePart) !void {
        const old = self.images;
        const out = try alloc.alloc(prov_api.ImagePart, old.len + 1);
        errdefer alloc.free(out);
        @memcpy(out[0..old.len], old);
        const mime = try alloc.dupe(u8, part.mime_type);
        errdefer alloc.free(mime);
        const data = try alloc.dupe(u8, part.data);
        out[old.len] = .{ .mime_type = mime, .data = data };
        alloc.free(old);
        self.images = out;
    }
};

/// What to expand into the content of a turn.
pub const ExpandOpts = struct {
    /// A Pi-profile run, independently of provider/OAuth prompt-guard exemptions.
    pi: bool = false,
    /// The `@file` arguments of the command line, without the `@`.
    files: []const []const u8 = &.{},
    /// The text of the message.
    text: []const u8 = "",
    /// The piped stdin. It comes first, as it does in pi.
    stdin: ?[]const u8 = null,
    /// Filled when a read is refused for size, so the caller can name the file
    /// and the ceiling (`refusalText`). The error stays `error.FileTooLarge`.
    refused: ?*Refused = null,
};

/// What Pi's settings say about the pictures of a prompt.
///
/// `images.autoResize` (`core/settings-manager.js` `getImageAutoResize`,
/// `core/settings-defaults.js`: true) is read by `AgentSession._normalizePromptImages`
/// and handed to `processImage`: off attaches the bytes the file holds,
/// unresized and with no note.
pub const NormalizeOpts = struct {
    /// Pi's `images.autoResize`.
    auto_resize_images: bool = true,
    /// RPC attachments have no prior file or clipboard check. Require a
    /// decodable image even when the user wants to retain the original bytes.
    strict_inline: bool = false,
};

/// The path of a `@path` word, or null when the word is not one.
///
/// pi's rule: a word of the command line that starts with `@` names a file.
pub fn argPath(word: []const u8) ?[]const u8 {
    if (word.len < 2 or word[0] != '@') return null;
    return word[1..];
}

/// Expand CLI `@file` arguments; native mode also expands in-prompt @tokens.
///
/// The text is the piped stdin, then the `@file` contents, then the message,
/// with no inserted separators. An image file becomes an image part.
///
/// The read ceiling follows the mode: native mode keeps `max_image_bytes`,
/// which is where its own refusals of an oversized picture come from, and a
/// Pi-profile run reads up to `pi_max_file_bytes` so a picture Pi would resize
/// reaches the resize (`cli/file-processor.js` reads the whole file).
pub fn expand(alloc: std.mem.Allocator, opts: ExpandOpts) !Content {
    if (opts.pi) return expandWith(alloc, opts, GuardedReader{
        .max_bytes = pi_max_file_bytes,
        .refused = opts.refused,
    });
    return expandWith(alloc, opts, GuardedReader{});
}

/// Expand with a byte reader. The product uses GuardedReader; deterministic
/// replay can supply bytes without weakening or recompiling the path guard.
pub fn expandWith(alloc: std.mem.Allocator, opts: ExpandOpts, reader: anytype) !Content {
    // Pi's CLI collects `@file` arguments, not tokens inside a prompt.
    if (opts.pi) return expandPi(alloc, opts, reader);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var images: std.ArrayListUnmanaged(prov_api.ImagePart) = .empty;
    errdefer {
        for (images.items) |img| {
            alloc.free(img.mime_type);
            alloc.free(img.data);
        }
        images.deinit(alloc);
    }

    if (opts.stdin) |text| try out.appendSlice(alloc, text);

    for (opts.files) |path| {
        var loaded = try readFileArgWith(alloc, path, reader, false);
        defer loaded.deinit(alloc);
        try appendLoaded(alloc, &out, &images, path, loaded);
    }

    try expandTokens(alloc, opts.text, &out, &images, reader);

    const text = try out.toOwnedSlice(alloc);
    errdefer alloc.free(text);
    return .{ .text = text, .images = try images.toOwnedSlice(alloc) };
}

/// The Pi-profile expansion, allocated at its exact size.
///
/// Every file is read first, the text and the number of images are measured,
/// and each is allocated once. Growing an `ArrayList` tries `resize` before
/// `alloc`, so whether a growth step allocates memory depends on the heap
/// layout; an allocation-failure sweep then counts a different number of
/// allocations from run to run. Fixed-size allocation keeps the count a
/// property of the inputs alone.
fn expandPi(alloc: std.mem.Allocator, opts: ExpandOpts, reader: anytype) !Content {
    const PiFile = struct { target: pi_exec.Target, loaded: Loaded };
    const files = try alloc.alloc(PiFile, opts.files.len);
    var count: usize = 0;
    defer {
        for (files[0..count]) |*file| {
            file.loaded.deinit(alloc);
            file.target.deinit(alloc);
        }
        alloc.free(files);
    }
    for (opts.files) |path| {
        if (path.len == 0) return error.EmptyFilePath;
        // The label is lexical absolute spelling, not realpath or the CLI
        // argument. The byte reader still enforces the path wall.
        const target = try pi_exec.target(alloc, path, "", null);
        errdefer target.deinit(alloc);
        const loaded = readFileArgWith(alloc, target.open, reader, true) catch |err| {
            // The label is the readable absolute spelling; the reader only
            // knows the path it opens, so the refusal is named here.
            if (opts.refused) |refused| {
                if (refused.ceiling != 0) refused.setPath(target.abs);
            }
            return err;
        };
        files[count] = .{ .target = target, .loaded = loaded };
        count += 1;
    }

    var text_size: usize = opts.text.len;
    if (opts.stdin) |text| text_size += text.len;
    var image_count: usize = 0;
    for (files[0..count]) |file| {
        if (file.loaded.text) |text| {
            text_size += std.fmt.count("<file name=\"{s}\">\n{s}\n</file>\n", .{ file.target.abs, text });
        } else if (file.loaded.image != null or file.loaded.notice != null) {
            text_size += std.fmt.count("<file name=\"{s}\">{s}</file>\n", .{ file.target.abs, file.loaded.referenceText() });
            if (file.loaded.image != null) image_count += 1;
        }
    }

    const text = try alloc.alloc(u8, text_size);
    errdefer alloc.free(text);
    const images = try alloc.alloc(prov_api.ImagePart, image_count);
    var image_at: usize = 0;
    errdefer {
        for (images[0..image_at]) |image| {
            alloc.free(image.mime_type);
            alloc.free(image.data);
        }
        alloc.free(images);
    }

    var at: usize = 0;
    if (opts.stdin) |stdin_text| {
        @memcpy(text[at..][0..stdin_text.len], stdin_text);
        at += stdin_text.len;
    }
    for (files[0..count]) |file| {
        if (file.loaded.text) |body| {
            const piece = std.fmt.bufPrint(text[at..], "<file name=\"{s}\">\n{s}\n</file>\n", .{ file.target.abs, body }) catch unreachable;
            at += piece.len;
        } else if (file.loaded.image != null or file.loaded.notice != null) {
            const piece = std.fmt.bufPrint(text[at..], "<file name=\"{s}\">{s}</file>\n", .{ file.target.abs, file.loaded.referenceText() }) catch unreachable;
            at += piece.len;
            if (file.loaded.image) |image| {
                const mime = try alloc.dupe(u8, image.mime_type);
                errdefer alloc.free(mime);
                const data = try alloc.dupe(u8, image.data);
                errdefer alloc.free(data);
                images[image_at] = .{ .mime_type = mime, .data = data };
                image_at += 1;
            }
        }
    }
    @memcpy(text[at..][0..opts.text.len], opts.text);
    at += opts.text.len;
    std.debug.assert(at == text_size);
    return .{ .text = text, .images = images };
}

/// Replace the `@path` tokens of `text` with the content of the file.
///
/// A token is an `@` at the start of the text or right after a space, and
/// the path runs to the next space. An `@` with no path is left alone: it is
/// punctuation, not a file.
fn expandTokens(
    alloc: std.mem.Allocator,
    text: []const u8,
    out: *std.ArrayListUnmanaged(u8),
    images: *std.ArrayListUnmanaged(prov_api.ImagePart),
    reader: anytype,
) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '@' and (i == 0 or isSpace(text[i - 1]))) {
            var path_end = i + 1;
            while (path_end < text.len and !isSpace(text[path_end])) path_end += 1;
            if (path_end > i + 1) {
                const path = text[i + 1 .. path_end];
                var loaded = try readFileArgWith(alloc, path, reader, false);
                defer loaded.deinit(alloc);
                try appendLoaded(alloc, out, images, path, loaded);
                i = path_end;
                continue;
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Add the content of one file to the text and the image list.
///
/// A text file is inlined, wrapped as untrusted input. An image is attached
/// as an image part, and the text says that it is there so the model knows
/// that it is looking at a picture.
fn appendLoaded(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    images: *std.ArrayListUnmanaged(prov_api.ImagePart),
    path: []const u8,
    loaded: Loaded,
) !void {
    if (loaded.text) |text| {
        const wrapped = try prov_api.wrapUntrustedNamed(alloc, "file", path, text);
        defer alloc.free(wrapped);
        try out.appendSlice(alloc, wrapped);
        try out.append(alloc, '\n');
        return;
    }
    if (loaded.image) |img| {
        const note = "an image is attached to this message";
        const wrapped = try prov_api.wrapUntrustedNamed(alloc, "image", path, note);
        defer alloc.free(wrapped);
        try out.appendSlice(alloc, wrapped);
        try out.append(alloc, '\n');

        const mime = try alloc.dupe(u8, img.mime_type);
        errdefer alloc.free(mime);
        const data = try alloc.dupe(u8, img.data);
        errdefer alloc.free(data);
        try images.append(alloc, .{ .mime_type = mime, .data = data });
    }
}

/// Read one `@file` argument.
///
/// The read goes through `path_guard`, so a path outside the workspace fails
/// with `error.AccessDenied`, the same error the file tools return.
pub fn readFileArg(alloc: std.mem.Allocator, path: []const u8) !Loaded {
    return readFileArgWith(alloc, path, GuardedReader{}, false);
}

/// Read a local preview through the same workspace guard and size cap as a Pi file argument.
pub fn readPreviewBytes(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    return (GuardedReader{ .max_bytes = pi_max_file_bytes }).read(alloc, path);
}

/// The guarded reader of the `@file` path.
///
/// `max_bytes` is the ceiling of the read: `max_image_bytes` in native mode,
/// `pi_max_file_bytes` in a Pi-profile run (see `expand`). A refusal records
/// the file and the ceiling in `refused` when the caller asked for them, so
/// the run can name both in its message.
const GuardedReader = struct {
    max_bytes: usize = max_image_bytes,
    refused: ?*Refused = null,

    pub fn read(self: @This(), alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        var file = try path_guard.openFile(alloc, path, .{ .mode = .read_only });
        defer file.close(iog.get());
        const stat = try file.stat(iog.get());
        if (stat.size > self.max_bytes) {
            if (self.refused) |refused| refused.* = .{ .size = stat.size, .ceiling = self.max_bytes };
            return error.FileTooLarge;
        }
        // Read into one allocation of the file's size. `allocRemaining` grows
        // an array, and an in-place `resize` is not an allocation: the number
        // of allocations would then depend on the heap layout, which is what
        // an allocation-failure sweep observes.
        const size: usize = @intCast(stat.size);
        const bytes = try alloc.alloc(u8, size);
        errdefer alloc.free(bytes);
        var got: usize = 0;
        while (got < size) {
            const n = try iog.fileRead(file, bytes[got..]);
            if (n == 0) break;
            got += n;
        }
        if (got == size) return bytes;
        // The file changed while it was read. Return exactly the bytes seen,
        // again without a resize.
        const exact = try alloc.dupe(u8, bytes[0..got]);
        alloc.free(bytes);
        return exact;
    }
};

fn readFileArgWith(alloc: std.mem.Allocator, path: []const u8, reader: anytype, pi: bool) !Loaded {
    if (path.len == 0) return error.EmptyFilePath;
    const raw = try reader.read(alloc, path);
    defer alloc.free(raw);
    if (pi and raw.len == 0) return .{};

    const mime = if (pi) pi_exec.detectImageMime(raw[0..@min(raw.len, sniff_bytes)]) else detectImageMimeType(raw);
    if (mime) |m| {
        if (pi) {
            const inline_mimes = std.StaticStringMap(void).initComptime(.{
                .{ "image/png", {} }, .{ "image/jpeg", {} }, .{ "image/gif", {} }, .{ "image/webp", {} },
            });
            // Do not send a BMP as if Pi supported it inline. Conversion and
            // resizing need a codec; retain named errors, never fake success.
            if (!inline_mimes.has(m)) return error.ImageConversionUnsupported;
            // `processFileArguments(parsed.fileArgs, { autoResizeImages: false })`
            // (`main.js`): the picture goes out with the file's own bytes and
            // the reference is empty. `AgentSession._normalizePromptImages`
            // resizes it afterwards (`normalizePromptImages`). Only Pi's
            // dimensions decide admission; a header without them is pz's own
            // refusal, and it keeps Pi's words for a picture that cannot be
            // sent.
            const dim = pi_exec.imageDimensions(m, raw) orelse return .{ .notice = image_omitted };
            if (dim.width == 0 or dim.height == 0) return .{ .notice = image_omitted };
            return try encodePiImage(alloc, raw, m);
        }
        return try loadImage(alloc, raw, m);
    }

    if (raw.len > max_text_bytes) return error.FileTooLarge;
    if (pi) {
        const body = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
        return .{ .text = try pi_read.decodeText(alloc, body) };
    }
    return .{ .text = try decodeText(alloc, raw) };
}

const image_omitted = "[Image omitted: could not be resized below the inline image size limit.]";

/// The text of a file, as UTF-8.
///
/// A byte order mark is dropped and bytes that are not UTF-8 are replaced:
/// the model reads text, and a file with a stray byte is still a file.
fn decodeText(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const body = if (raw.len >= 3 and raw[0] == 0xEF and raw[1] == 0xBB and raw[2] == 0xBF) raw[3..] else raw;
    if (std.unicode.Utf8View.init(body)) |_| return try alloc.dupe(u8, body) else |_| {}
    return try utf8.sanitizeLossyAlloc(alloc, body);
}

/// Turn an image into an image part, native mode.
///
/// The pixel limit and the payload limit are hard here: a native `@file` over
/// either of them is refused, because a truncated payload is a broken picture,
/// not a smaller one. The Pi-profile path shrinks instead (`resizePiImage`).
fn loadImage(alloc: std.mem.Allocator, raw: []const u8, mime: []const u8) !Loaded {
    if (imageDimensions(raw, mime)) |dim| {
        if (dim.width > max_image_dimension or dim.height > max_image_dimension) {
            return error.ImageTooLarge;
        }
    }
    return encodeImage(alloc, raw, mime);
}

/// Encode already-admitted bytes without parsing their dimensions again.
fn encodeImage(alloc: std.mem.Allocator, raw: []const u8, mime: []const u8) !Loaded {
    const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
    if (enc_len >= max_image_base64_bytes) return error.ImagePayloadTooLarge;

    const data = try alloc.alloc(u8, enc_len);
    errdefer alloc.free(data);
    _ = std.base64.standard.Encoder.encode(data, raw);

    return .{ .image = .{
        .mime_type = try alloc.dupe(u8, mime),
        .data = data,
    } };
}

/// Pi's `AgentSession._normalizePromptImages` and the join that follows it.
///
/// `core/agent-session.js`:
///
/// ```js
/// const normalized = await this._normalizePromptImages(trigger.images);
/// const text = normalized.hints.length > 0 ? `${trigger.prompt}\n\n${normalized.hints.join("\n")}` : trigger.prompt;
/// messages.push({ role: "user", content: [{ type: "text", text }, ...normalized.images], ... });
/// ```
///
/// and `_normalizePromptImages` runs every attached picture through
/// `processImage(Buffer.from(image.data, "base64"), image.mimeType, {
/// autoResizeImages: this.settingsManager.getImageAutoResize(), ... })`: a
/// picture that is prepared replaces the attachment, a picture that cannot be
/// resized is dropped and its words (`processed.message`) become a hint.
///
/// So this is the second stage: the pictures of the content are resized with
/// Pi's limits and candidate ladder (`pi_image.prepare`, the code the `read`
/// tool walks), and the hints are appended to the END of the text, after a
/// blank line, joined by "\n". It is the same call for the `@file` pictures of
/// the command line and for the picture the user pasted, which is what makes
/// both paths send Pi's one message.
pub fn normalizePromptImages(alloc: std.mem.Allocator, content: *Content, opts: NormalizeOpts) !void {
    if (content.images.len == 0) return;

    const Action = enum {
        /// Pi keeps the attachment's bytes: a picture inside every limit, or
        /// auto-resize is off.
        unchanged,
        /// Pi's resize prepared the picture; the plan's image replaces it.
        replaced,
        /// Pi dropped the picture; its words became a hint.
        dropped,
    };
    const Plan = struct {
        action: Action = .unchanged,
        /// The picture that goes out. Owned by the plan until it is applied.
        image: ?prov_api.ImagePart = null,
        /// The hint the picture adds (`image-process.js` `hints`), owned.
        hint: ?[]u8 = null,
    };
    const plan = try alloc.alloc(Plan, content.images.len);
    defer alloc.free(plan);
    var done: usize = 0;
    var hint_count: usize = 0;
    var hint_size: usize = 0;
    // Whatever the plan prepared and the application did not take is freed
    // here; a failure half way leaves the content exactly as it was.
    defer for (plan[0..done]) |item| {
        if (item.image) |image| {
            alloc.free(image.mime_type);
            alloc.free(image.data);
        }
        if (item.hint) |hint| alloc.free(hint);
    };
    for (content.images, 0..) |image, i| {
        plan[i] = .{};
        done = i + 1;
        // `processImage` with `autoResizeImages: false` sends the file's own
        // bytes and adds no hint for a format Pi sends inline.
        if (!opts.auto_resize_images and !opts.strict_inline) continue;
        const raw_len = std.base64.standard.Decoder.calcSizeForSlice(image.data) catch return error.InvalidImageData;
        const raw = try alloc.alloc(u8, raw_len);
        defer alloc.free(raw);
        std.base64.standard.Decoder.decode(raw, image.data) catch return error.InvalidImageData;
        if (opts.strict_inline) {
            const received = detectImageMimeType(raw) orelse return error.InvalidImageData;
            if (!std.mem.eql(u8, received, image.mime_type)) return error.InvalidImageData;
            if (std.mem.eql(u8, received, "image/gif") and
                !std.mem.startsWith(u8, raw, "GIF87a") and !std.mem.startsWith(u8, raw, "GIF89a")) return error.InvalidImageData;
        }
        const limits: pi_image.Options = if (opts.auto_resize_images) .{} else .{
            .max_width = std.math.maxInt(u32),
            .max_height = std.math.maxInt(u32),
            .max_bytes = std.math.maxInt(usize),
        };
        switch (try pi_image.prepare(alloc, image.mime_type, raw, limits)) {
            .ok => |outcome| {
                var prepared = outcome;
                defer prepared.deinit(alloc);
                // `resizeImageInProcess`: a picture already inside every limit
                // comes back as its own bytes (`Buffer.from(inputBytes)`) and
                // its own mime type, so the attachment is the one that was
                // there and no hint is added (`formatDimensionNote` is
                // undefined when `wasResized` is false).
                if (!prepared.resized) continue;
                const data = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(prepared.data.len));
                errdefer alloc.free(data);
                _ = std.base64.standard.Encoder.encode(data, prepared.data);
                const mime = try alloc.dupe(u8, prepared.mime_type);
                errdefer alloc.free(mime);
                // The picture that was scaled carries `formatDimensionNote`:
                // the model's map from what it sees to the picture on disk.
                const note = try pi_image.dimensionNote(alloc, prepared.original_width, prepared.original_height, prepared.width, prepared.height);
                plan[i] = .{
                    .action = .replaced,
                    .image = .{ .mime_type = mime, .data = data },
                    .hint = note,
                };
                hint_count += 1;
                hint_size += note.len;
            },
            .failed => |why| {
                if (opts.strict_inline) return error.InvalidImageData;
                // `hints.push(processed.message)` and no image.
                const text_hint = try alloc.dupe(u8, why.text());
                plan[i] = .{ .action = .dropped, .hint = text_hint };
                hint_count += 1;
                hint_size += text_hint.len;
            },
        }
    }

    // Nothing was scaled and nothing was dropped: the message is the one the
    // expansion built, and Pi's join would change no byte of it.
    var changed = false;
    for (plan[0..done]) |item| {
        if (item.action != .unchanged or item.hint != null) changed = true;
    }
    if (!changed) return;

    var kept: usize = 0;
    for (plan[0..done]) |item| switch (item.action) {
        .unchanged, .replaced => kept += 1,
        .dropped => {},
    };

    // `content.text` is Pi's `trigger.prompt`; the hints follow it after a
    // blank line, joined by "\n" (`${trigger.prompt}\n\n${hints.join("\n")}`).
    const text = try alloc.alloc(u8, content.text.len + if (hint_count == 0) 0 else 2 + hint_size + hint_count - 1);
    errdefer alloc.free(text);
    const images = try alloc.alloc(prov_api.ImagePart, kept);
    errdefer alloc.free(images);

    @memcpy(text[0..content.text.len], content.text);
    var at = content.text.len;
    if (hint_count > 0) {
        text[at] = '\n';
        text[at + 1] = '\n';
        at += 2;
        var first = true;
        for (plan[0..done]) |item| {
            const hint = item.hint orelse continue;
            if (!first) {
                text[at] = '\n';
                at += 1;
            }
            @memcpy(text[at..][0..hint.len], hint);
            at += hint.len;
            first = false;
        }
    }
    std.debug.assert(at == text.len);

    var image_at: usize = 0;
    for (plan[0..done], 0..) |*item, i| {
        switch (item.action) {
            .unchanged => {
                // The part moves over as it is: the content owns it.
                images[image_at] = content.images[i];
                image_at += 1;
            },
            .replaced => {
                images[image_at] = item.image.?;
                image_at += 1;
                item.image = null;
                alloc.free(content.images[i].mime_type);
                alloc.free(content.images[i].data);
            },
            .dropped => {
                alloc.free(content.images[i].mime_type);
                alloc.free(content.images[i].data);
            },
        }
    }
    std.debug.assert(image_at == kept);
    alloc.free(content.text);
    alloc.free(content.images);
    content.text = text;
    content.images = images;
}

/// Encode image bytes as a Pi image part: base64, without a payload check.
///
/// Pi does not check the payload when auto-resize is off (`processImage` sends
/// `Buffer.from(bytes)`), and a picture the resize prepared is already under
/// the limit. The payload refusal is native mode's, not Pi's.
fn encodePiImage(alloc: std.mem.Allocator, raw: []const u8, mime: []const u8) !Loaded {
    const data = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    errdefer alloc.free(data);
    _ = std.base64.standard.Encoder.encode(data, raw);
    return .{ .image = .{
        .mime_type = try alloc.dupe(u8, mime),
        .data = data,
    } };
}

/// Turn raw image bytes into an image part.
///
/// The bytes are sniffed, not trusted: a file that is not an image pz can
/// attach gives null. The pixel and the payload limits are the ones the
/// `@file` path uses, so a picture that is too big is refused the same way
/// whichever way it arrived.
pub fn imagePartFromBytes(alloc: std.mem.Allocator, raw: []const u8) !?prov_api.ImagePart {
    const mime = detectImageMimeType(raw) orelse return null;
    var loaded = try loadImage(alloc, raw, mime);
    defer loaded.deinit(alloc);
    const img = loaded.image orelse return null;
    // The part moves out of the loaded value, so the defer does not free it.
    loaded.image = null;
    return img;
}

/// The media type of an image, by content sniffing.
///
/// pi does not trust the extension: the first bytes decide. A PNG that is
/// animated is not an image pz can inline, so it is text.
pub fn detectImageMimeType(buf: []const u8) ?[]const u8 {
    if (startsWith(buf, &.{ 0xFF, 0xD8, 0xFF })) {
        // 0xF7 is a JPEG SOI with a bad marker: pi refuses it.
        if (buf.len > 3 and buf[3] == 0xF7) return null;
        return "image/jpeg";
    }
    if (startsWith(buf, &png_signature)) {
        if (isPng(buf) and !isAnimatedPng(buf)) return "image/png";
        return null;
    }
    if (startsWithAscii(buf, 0, "GIF")) return "image/gif";
    if (startsWithAscii(buf, 0, "RIFF") and startsWithAscii(buf, 8, "WEBP")) return "image/webp";
    if (startsWithAscii(buf, 0, "BM") and isBmp(buf)) return "image/bmp";
    return null;
}

const png_signature = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };

fn startsWith(buf: []const u8, prefix: []const u8) bool {
    if (buf.len < prefix.len) return false;
    return std.mem.eql(u8, buf[0..prefix.len], prefix);
}

fn startsWithAscii(buf: []const u8, at: usize, text: []const u8) bool {
    if (buf.len < at + text.len) return false;
    return std.mem.eql(u8, buf[at..][0..text.len], text);
}

fn readU32Be(buf: []const u8, at: usize) u32 {
    return (@as(u32, buf[at]) << 24) |
        (@as(u32, buf[at + 1]) << 16) |
        (@as(u32, buf[at + 2]) << 8) |
        @as(u32, buf[at + 3]);
}

fn readU16Be(buf: []const u8, at: usize) u16 {
    return (@as(u16, buf[at]) << 8) | @as(u16, buf[at + 1]);
}

fn readU32Le(buf: []const u8, at: usize) u32 {
    return (@as(u32, buf[at])) |
        (@as(u32, buf[at + 1]) << 8) |
        (@as(u32, buf[at + 2]) << 16) |
        (@as(u32, buf[at + 3]) << 24);
}

fn readU16Le(buf: []const u8, at: usize) u16 {
    return (@as(u16, buf[at])) | (@as(u16, buf[at + 1]) << 8);
}

/// A PNG that carries an IHDR chunk of the right size.
fn isPng(buf: []const u8) bool {
    if (buf.len < 16) return false;
    if (readU32Be(buf, png_signature.len) != 13) return false;
    return startsWithAscii(buf, 12, "IHDR");
}

/// A PNG that carries an `acTL` chunk is animated, and pz does not inline it.
fn isAnimatedPng(buf: []const u8) bool {
    var offset: usize = png_signature.len;
    while (offset + 8 <= buf.len) {
        const chunk_len = readU32Be(buf, offset);
        const type_at = offset + 4;
        if (startsWithAscii(buf, type_at, "acTL")) return true;
        if (startsWithAscii(buf, type_at, "IDAT")) return false;
        const next = offset + 8 + @as(usize, chunk_len) + 4;
        if (next <= offset or next > buf.len) return false;
        offset = next;
    }
    return false;
}

/// A BMP with a header pz can read the size of.
fn isBmp(buf: []const u8) bool {
    if (buf.len < 26) return false;

    const declared_size = readU32Le(buf, 2);
    const pixel_offset = readU32Le(buf, 10);
    const dib_size = readU32Le(buf, 14);
    if (declared_size != 0 and declared_size < 26) return false;
    // JavaScript numbers hold this sum; widen before adding the untrusted u32.
    if (@as(u64, pixel_offset) < 14 + @as(u64, dib_size)) return false;
    if (declared_size != 0 and pixel_offset >= declared_size) return false;

    var planes: u16 = undefined;
    var bits: u16 = undefined;
    if (dib_size == 12) {
        planes = readU16Le(buf, 22);
        bits = readU16Le(buf, 24);
    } else if (dib_size >= 40 and dib_size <= 124) {
        if (buf.len < 30) return false;
        planes = readU16Le(buf, 26);
        bits = readU16Le(buf, 28);
    } else {
        return false;
    }

    if (planes != 1) return false;
    return bits == 1 or bits == 4 or bits == 8 or bits == 16 or bits == 24 or bits == 32;
}

/// The size of an image, in pixels.
///
/// The size is read from the header of the file, not from a decode: pz never
/// decodes an image, it only refuses the ones that are too large.
pub fn imageDimensions(buf: []const u8, mime: []const u8) ?Dimensions {
    if (std.mem.eql(u8, mime, "image/png")) return pngDimensions(buf);
    if (std.mem.eql(u8, mime, "image/gif")) return gifDimensions(buf);
    if (std.mem.eql(u8, mime, "image/bmp")) return bmpDimensions(buf);
    if (std.mem.eql(u8, mime, "image/jpeg")) return jpegDimensions(buf);
    if (std.mem.eql(u8, mime, "image/webp")) return webpDimensions(buf);
    return null;
}

fn pngDimensions(buf: []const u8) ?Dimensions {
    if (buf.len < 24) return null;
    return .{ .width = readU32Be(buf, 16), .height = readU32Be(buf, 20) };
}

fn gifDimensions(buf: []const u8) ?Dimensions {
    if (buf.len < 10) return null;
    return .{ .width = readU16Le(buf, 6), .height = readU16Le(buf, 8) };
}

fn bmpDimensions(buf: []const u8) ?Dimensions {
    if (buf.len < 26) return null;
    const dib_size = readU32Le(buf, 14);
    if (dib_size == 12) {
        if (buf.len < 22) return null;
        return .{ .width = readU16Le(buf, 18), .height = readU16Le(buf, 20) };
    }
    if (dib_size < 40 or buf.len < 26) return null;
    const width = readU32Le(buf, 18);
    const height = readU32Le(buf, 22);
    // A negative height means a top-down bitmap.
    const h: u32 = if (height > 0x7FFF_FFFF) (~height + 1) else height;
    return .{ .width = width, .height = h };
}

/// The size of a JPEG, from the frame header.
fn jpegDimensions(buf: []const u8) ?Dimensions {
    var i: usize = 2;
    while (i + 4 <= buf.len) {
        if (buf[i] != 0xFF) return null;
        const marker = buf[i + 1];
        // The markers that carry no length.
        if (marker == 0xD8 or marker == 0xD9 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            i += 2;
            continue;
        }
        if (i + 4 > buf.len) return null;
        const seg_len = readU16Be(buf, i + 2);
        if (seg_len < 2) return null;
        // SOF0..SOF15, except the markers that are not a frame header.
        if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
            if (i + 9 > buf.len) return null;
            return .{ .height = readU16Be(buf, i + 5), .width = readU16Be(buf, i + 7) };
        }
        i += 2 + @as(usize, seg_len);
    }
    return null;
}

/// The size of a WebP, from its chunk header.
fn webpDimensions(buf: []const u8) ?Dimensions {
    if (buf.len < 30) return null;
    if (startsWithAscii(buf, 12, "VP8X")) {
        const width = (@as(u32, buf[24]) | (@as(u32, buf[25]) << 8) | (@as(u32, buf[26]) << 16)) + 1;
        const height = (@as(u32, buf[27]) | (@as(u32, buf[28]) << 8) | (@as(u32, buf[29]) << 16)) + 1;
        return .{ .width = width, .height = height };
    }
    if (startsWithAscii(buf, 12, "VP8 ")) {
        // The start code of the frame, then two 16-bit sizes of 14 bits.
        if (buf.len < 30) return null;
        if (buf[23] != 0x9D or buf[24] != 0x01 or buf[25] != 0x2A) return null;
        const width = readU16Le(buf, 26) & 0x3FFF;
        const height = readU16Le(buf, 28) & 0x3FFF;
        return .{ .width = width, .height = height };
    }
    if (startsWithAscii(buf, 12, "VP8L")) {
        if (buf.len < 25) return null;
        const bits = @as(u32, buf[21]) |
            (@as(u32, buf[22]) << 8) |
            (@as(u32, buf[23]) << 16) |
            (@as(u32, buf[24]) << 24);
        const width = (bits & 0x3FFF) + 1;
        const height = ((bits >> 14) & 0x3FFF) + 1;
        return .{ .width = width, .height = height };
    }
    return null;
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

/// How deep the walk of a resource directory goes.
///
/// A tree deeper than this is refused: a run that cannot see the whole tree
/// must say so, not report that there is nothing there.
pub const max_resource_depth: u32 = 32;

/// The resource paths a path holds.
///
/// A path that names a file is one resource. A path that names a directory is
/// walked the way pi walks it: a directory that holds the marker is the
/// resource itself, and the directories inside it are not looked at; a
/// directory that does not hold the marker is walked further. The
/// subdirectories are read in name order, so the same tree always gives the
/// same list.
pub fn resourcePaths(alloc: std.mem.Allocator, path: []const u8, marker: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }

    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => return out.toOwnedSlice(alloc),
        else => return err,
    };
    if (stat.kind == .directory) {
        try collectResourceDirs(alloc, &out, path, marker, 0);
    } else {
        const copy = try alloc.dupe(u8, path);
        errdefer alloc.free(copy);
        try out.append(alloc, copy);
    }
    return out.toOwnedSlice(alloc);
}

/// The directories of a resource tree that hold the marker.
fn collectResourceDirs(
    alloc: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    dir_path: []const u8,
    marker: []const u8,
    depth: u32,
) !void {
    if (depth > max_resource_depth) return error.ResourcePathTooDeep;

    // A directory that holds the marker IS the resource: the directories
    // inside it are not looked at.
    if (try holdsMarker(dir_path, marker)) {
        const dup = try alloc.dupe(u8, dir_path);
        errdefer alloc.free(dup);
        try out.append(alloc, dup);
        return;
    }

    // `cwd().openDir` takes a relative path as readily as an absolute one, so
    // a `--skill` entry given as a relative path is walked the same way.
    var dir = profileReviewOpenDir(dir_path, true) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer dir.close(iog.get());

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }
    {
        var iter = dir.iterate();
        while (try iter.next(iog.get())) |entry| {
            if (entry.kind != .directory) continue;
            const name = try alloc.dupe(u8, entry.name);
            errdefer alloc.free(name);
            try names.append(alloc, name);
        }
    }
    std.mem.sort([]const u8, names.items, {}, lessByName);

    for (names.items) |name| {
        const sub = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ dir_path, std.fs.path.sep, name });
        defer alloc.free(sub);
        try collectResourceDirs(alloc, out, sub, marker, depth + 1);
    }
}

/// Does the directory hold the marker file?
fn holdsMarker(dir_path: []const u8, marker: []const u8) !bool {
    var dir = profileReviewOpenDir(dir_path, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer dir.close(iog.get());
    const stat = profileReviewMarkerStat(dir, dir_path, marker) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    return stat.kind == .file;
}

// Test-only I/O fault seam for nonmissing resource failures.
pub var profile_review_fault: ?struct { path: []const u8, stage: enum { open, stat } } = null;
fn profileReviewOpenDir(path: []const u8, comptime iterate: bool) !std.Io.Dir {
    if (@import("builtin").is_test) {
        if (profile_review_fault) |fault| {
            if (fault.stage == .open and std.mem.eql(u8, path, fault.path)) return error.AccessDenied;
        }
    }
    return std.Io.Dir.cwd().openDir(iog.get(), path, .{ .iterate = iterate });
}
fn profileReviewMarkerStat(dir: std.Io.Dir, path: []const u8, marker: []const u8) !std.Io.Dir.Stat {
    if (@import("builtin").is_test) {
        if (profile_review_fault) |fault| {
            if (fault.stage == .stat and std.mem.eql(u8, path, fault.path)) return error.AccessDenied;
        }
    }
    return dir.statFile(iog.get(), marker, .{});
}

fn lessByName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "w3a file_args argPath names the file of an @word" {
    try testing.expectEqualStrings("a.md", argPath("@a.md").?);
    try testing.expect(argPath("a.md") == null);
    try testing.expect(argPath("@") == null);
}

test "w3a file_args detectImageMimeType sniffs the content, not the name" {
    const png = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualStrings("image/png", detectImageMimeType(&png).?);

    const jpeg = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0 };
    try testing.expectEqualStrings("image/jpeg", detectImageMimeType(&jpeg).?);

    const gif = [_]u8{ 'G', 'I', 'F', '8', '9', 'a' };
    try testing.expectEqualStrings("image/gif", detectImageMimeType(&gif).?);

    const text = "hello";
    try testing.expect(detectImageMimeType(text) == null);
}

test "w3a file_args detectImageMimeType refuses an animated png" {
    var png: [48]u8 = @splat(0);
    // The PNG signature.
    png[0] = 0x89;
    png[1] = 'P';
    png[2] = 'N';
    png[3] = 'G';
    png[4] = 0x0D;
    png[5] = 0x0A;
    png[6] = 0x1A;
    png[7] = 0x0A;
    // The IHDR chunk: a length of 13 and the type.
    png[11] = 13;
    png[12] = 'I';
    png[13] = 'H';
    png[14] = 'D';
    png[15] = 'R';
    // An `acTL` chunk behind it marks an animated PNG.
    png[37] = 'a';
    png[38] = 'c';
    png[39] = 'T';
    png[40] = 'L';

    // The `acTL` chunk marks an animated PNG, and an animated PNG is text.
    try testing.expect(detectImageMimeType(&png) == null);

    // Without the `acTL` chunk the same file is a plain PNG.
    png[37] = 'I';
    png[38] = 'D';
    png[39] = 'A';
    png[40] = 'T';
    try testing.expectEqualStrings("image/png", detectImageMimeType(&png).?);
}

test "w3a file_args expand inlines the content of an @file argument" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.md", .data = "the file text" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var content = try expand(testing.allocator, .{ .files = &.{"a.md"} });
    defer content.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, content.text, "the file text") != null);
    try testing.expectEqual(@as(usize, 0), content.images.len);
}

test "w3a file_args expand replaces an @path token in the message" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.md", .data = "inlined" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var content = try expand(testing.allocator, .{ .text = "look at @a.md please" });
    defer content.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, content.text, "inlined") != null);
    try testing.expect(std.mem.indexOf(u8, content.text, "@a.md") == null);
    try testing.expect(std.mem.indexOf(u8, content.text, "look at") != null);
    try testing.expect(std.mem.indexOf(u8, content.text, "please") != null);
}

test "w3a file_args expand leaves an @ with no path alone" {
    // An `@` with no path is punctuation, not a file.
    var content = try expand(testing.allocator, .{ .text = "mail me @ home" });
    defer content.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, content.text, "mail me @ home") != null);
}

test "w3a file_args expand refuses a path outside the workspace" {
    var outer = testing.tmpDir(.{});
    defer outer.cleanup();
    try outer.dir.writeFile(iog.get(), .{ .sub_path = "secret.md", .data = "nope" });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try testing.expectError(
        error.AccessDenied,
        expand(testing.allocator, .{ .files = &.{"../secret.md"} }),
    );
}

test "w3a file_args readFileArg refuses a file that is too large" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, max_text_bytes + 16);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "big.txt", .data = big });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try testing.expectError(error.FileTooLarge, readFileArg(testing.allocator, "big.txt"));
}

test "w3a file_args readFileArg attaches an image as an image part" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var png = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    png[16] = 0;
    png[17] = 0;
    png[18] = 0;
    png[19] = 4;
    png[20] = 0;
    png[21] = 0;
    png[22] = 0;
    png[23] = 4;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.png", .data = &png });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var loaded = try readFileArg(testing.allocator, "a.png");
    defer loaded.deinit(testing.allocator);
    try testing.expect(loaded.text == null);
    const img = loaded.image orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("image/png", img.mime_type);
    try testing.expect(img.data.len > 0);
}

test "w3a file_args appendImage adds the picture to the content" {
    const alloc = std.testing.allocator;
    var content = Content{ .text = try alloc.dupe(u8, "look at this"), .images = &.{} };
    defer content.deinit(alloc);

    const mime = try alloc.dupe(u8, "image/png");
    defer alloc.free(mime);
    const data = try alloc.dupe(u8, "AAAA");
    defer alloc.free(data);

    try content.appendImage(alloc, .{ .mime_type = mime, .data = data });

    try testing.expectEqual(@as(usize, 1), content.images.len);
    try testing.expectEqualStrings("image/png", content.images[0].mime_type);
    try testing.expectEqualStrings("AAAA", content.images[0].data);
    // The content owns its own copy: the caller's bytes are still theirs.
    try testing.expect(@intFromPtr(content.images[0].data.ptr) != @intFromPtr(data.ptr));
}

test "w3a file_args imagePartFromBytes turns a png into an image part" {
    const alloc = std.testing.allocator;
    var png = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };

    const part = (try imagePartFromBytes(alloc, &png)) orelse return error.TestUnexpectedResult;
    defer {
        alloc.free(part.mime_type);
        alloc.free(part.data);
    }
    try testing.expectEqualStrings("image/png", part.mime_type);
    // The payload is base64: four thirds of the raw bytes, rounded up.
    try testing.expectEqual(std.base64.standard.Encoder.calcSize(png.len), part.data.len);

    // Bytes that are not an image give nothing at all.
    try testing.expect((try imagePartFromBytes(alloc, "hello")) == null);
}

test "w3a file_args readFileArg refuses an image over the pixel limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var png = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    // 4000x4000 is over the 2000x2000 limit.
    png[16] = 0;
    png[17] = 0;
    png[18] = 0x0F;
    png[19] = 0xA0;
    png[20] = 0;
    png[21] = 0;
    png[22] = 0x0F;
    png[23] = 0xA0;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "big.png", .data = &png });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try testing.expectError(error.ImageTooLarge, readFileArg(testing.allocator, "big.png"));
}


test "w5q file_args resourcePaths names the file a path holds" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "two.md", .data = "x" });
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const file_path = try std.fmt.allocPrint(alloc, "{s}{c}two.md", .{ base, std.fs.path.sep });
    defer alloc.free(file_path);

    const found = try resourcePaths(alloc, file_path, "SKILL.md");
    defer {
        for (found) |p| alloc.free(p);
        alloc.free(found);
    }
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings(file_path, found[0]);
}

test "w5q file_args resourcePaths walks a directory of resource directories" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "skills/one");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "skills/one/SKILL.md", .data = "x" });
    try tmp.dir.createDirPath(iog.get(), "skills/two");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "skills/two/SKILL.md", .data = "x" });
    // A directory that holds no marker is not a resource of its own.
    try tmp.dir.createDirPath(iog.get(), "skills/three");

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const dir_path = try std.fmt.allocPrint(alloc, "{s}{c}skills", .{ base, std.fs.path.sep });
    defer alloc.free(dir_path);

    const found = try resourcePaths(alloc, dir_path, "SKILL.md");
    defer {
        for (found) |p| alloc.free(p);
        alloc.free(found);
    }
    try testing.expectEqual(@as(usize, 2), found.len);
    // In name order, the way pi reads the entries of a directory.
    try testing.expect(std.mem.endsWith(u8, found[0], "one"));
    try testing.expect(std.mem.endsWith(u8, found[1], "two"));
}

test "w5q file_args resourcePaths stops at a directory that holds the marker" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A directory that holds the marker is the resource itself, the way pi
    // reads it: the directories inside it are not looked at.
    try tmp.dir.createDirPath(iog.get(), "skills/one");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "skills/one/SKILL.md", .data = "x" });
    try tmp.dir.createDirPath(iog.get(), "skills/one/inner");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "skills/one/inner/SKILL.md", .data = "x" });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const dir_path = try std.fmt.allocPrint(alloc, "{s}{c}skills", .{ base, std.fs.path.sep });
    defer alloc.free(dir_path);

    const found = try resourcePaths(alloc, dir_path, "SKILL.md");
    defer {
        for (found) |p| alloc.free(p);
        alloc.free(found);
    }
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expect(std.mem.endsWith(u8, found[0], "one"));
}

test "w5q file_args resourcePaths names nothing for a path that is not there" {
    const alloc = testing.allocator;
    const found = try resourcePaths(alloc, "no/such/path", "SKILL.md");
    defer alloc.free(found);
    try testing.expectEqual(@as(usize, 0), found.len);
}

test "w5q file_args resourcePaths refuses a tree that is too deep to walk" {
    // Fail closed: a tree too deep to walk is an error, never an empty
    // result that reads as "there is nothing there".
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i <= max_resource_depth + 1) : (i += 1) {
        const printed = try std.fmt.bufPrint(buf[len..], "d{d}{c}", .{ i, std.fs.path.sep });
        len += printed.len;
    }
    try tmp.dir.createDirPath(iog.get(), buf[0..len]);

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);

    try testing.expectError(error.ResourcePathTooDeep, resourcePaths(alloc, base, "SKILL.md"));
}
