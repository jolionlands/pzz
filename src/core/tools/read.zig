//! Pi text-file read contract through the native guarded filesystem.
const std = @import("std");
const iog = @import("iog");
const path_guard = @import("path_guard.zig");
const tools = @import("../tools.zig");
const shared = @import("shared.zig");
const pi_exec = @import("pi_exec.zig");
const pi_image = @import("pi_image.zig");
const pi_args = @import("pi_args.zig");
const noop = @import("../testutil/noop_sink.zig");

pub const Err = error{ KindMismatch, InvalidArgs, OffsetBeyondEnd, NotFound, Denied, TooLarge, Io, OutOfMemory, Cancelled, UnsupportedFileUrlAuthority };
pub const ResolveReadPathOpts = struct {
    context: ?*anyopaque = null,
    exists: *const fn (?*anyopaque, []const u8) Err!bool,
    cancel: ?*tools.CancelSrc = null,

    fn probe(self: @This(), path: []const u8) Err!bool {
        if (self.cancel) |src| if (src.isCanceled()) return error.Cancelled;
        // Pi's fileExists catches every access exception. Allocation and our
        // explicit cancellation are execution failures, not access results.
        return self.exists(self.context, path) catch |err| switch (err) {
            error.OutOfMemory, error.Cancelled => return err,
            else => return false,
        };
    }
};

/// Pi core/tools/path-utils.js:45-78. Each candidate derives from the original,
/// never screenshot(NFD(path)); unchanged candidates are not probed.
pub fn resolveReadPath(alloc: std.mem.Allocator, path: []const u8, opts: ResolveReadPathOpts) Err![]u8 {
    return (try selectReadPathWith(alloc, path, opts)) orelse try alloc.dupe(u8, path);
}

// Null means the original (present or missing). Only an actual alternate owns
// storage, so the loop's original-exists path needs no new allocation or work.
pub fn selectReadPathWith(alloc: std.mem.Allocator, path: []const u8, opts: ResolveReadPathOpts) Err!?[]u8 {
    if (path.len > @import("../unicode_nfd.zig").max_bytes) return error.TooLarge;
    if (try opts.probe(path)) return null;
    const screenshot = try filenameVariant(alloc, path, .screenshot);
    defer alloc.free(screenshot);
    if (!std.mem.eql(u8, path, screenshot) and try opts.probe(screenshot)) return try alloc.dupe(u8, screenshot);
    const nfd = normalizeNfdPath(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return error.TooLarge,
        else => return error.InvalidArgs,
    };
    defer alloc.free(nfd);
    if (!std.mem.eql(u8, path, nfd) and try opts.probe(nfd)) return try alloc.dupe(u8, nfd);
    const curly = try filenameVariant(alloc, path, .curly);
    defer alloc.free(curly);
    if (!std.mem.eql(u8, path, curly) and try opts.probe(curly)) return try alloc.dupe(u8, curly);
    const combined = try filenameVariant(alloc, nfd, .curly);
    defer alloc.free(combined);
    if (!std.mem.eql(u8, path, combined) and try opts.probe(combined)) return try alloc.dupe(u8, combined);
    return null;
}

// JS String.normalize keeps lone UTF-16 units. Keep them opaque while applying
// the existing NFD implementation to scalar spans, before each actual fs probe.
fn normalizeNfdPath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const nfd = @import("../unicode_nfd.zig");
    if (std.unicode.utf8ValidateSlice(path)) return nfd.normalize(alloc, path);
    if (!std.unicode.wtf8ValidateSlice(path)) return error.InvalidArgs;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var start: usize = 0;
    var at: usize = 0;
    while (at < path.len) {
        const n = std.unicode.utf8ByteSequenceLength(path[at]) catch return error.InvalidArgs;
        const cp = std.unicode.wtf8Decode(path[at..][0..n]) catch return error.InvalidArgs;
        if (cp >= 0xd800 and cp <= 0xdfff) {
            const span = try nfd.normalize(alloc, path[start..at]);
            defer alloc.free(span);
            try out.appendSlice(alloc, span);
            try out.appendSlice(alloc, path[at..][0..n]);
            start = at + n;
        }
        at += n;
    }
    const tail = try nfd.normalize(alloc, path[start..]);
    defer alloc.free(tail);
    try out.appendSlice(alloc, tail);
    return out.toOwnedSlice(alloc);
}

fn filenameVariant(alloc: std.mem.Allocator, path: []const u8, kind: enum { screenshot, curly }) Err![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        const replace = switch (kind) {
            .curly => path[i] == '\'',
            .screenshot => path.len - i >= 4 and path[i] == ' ' and
                (std.ascii.toLower(path[i + 1]) == 'a' or std.ascii.toLower(path[i + 1]) == 'p') and
                std.ascii.toLower(path[i + 2]) == 'm' and path[i + 3] == '.',
        };
        if (replace) try out.appendSlice(alloc, switch (kind) { .curly => "\u{2019}", .screenshot => "\u{202f}" })
        else try out.append(alloc, path[i]);
    }
    return out.toOwnedSlice(alloc);
}

/// Shared by the loop's pre-authority resolution and standalone Pi handlers.
/// The caller owns a selected alternate; null retains the original spelling.
/// In particular, do not feed a selected U+202F spelling through normalizePath.
pub fn selectReadPath(alloc: std.mem.Allocator, abs: []const u8) Err!?[]u8 {
    var probe_alloc = alloc;
    return selectReadPathWith(alloc, abs, .{ .context = &probe_alloc, .exists = readPathExists });
}

fn readPathExists(context: ?*anyopaque, path: []const u8) Err!bool {
    const alloc: *const std.mem.Allocator = @ptrCast(@alignCast(context.?));
    return pathExists(alloc.*, path);
}

/// Existence only, equivalent to Node access(F_OK), including directories.
/// Never open or perform security admission before the authority boundary.
pub fn pathExists(alloc: std.mem.Allocator, path: []const u8) Err!bool {
    const host_path = pi_exec.hostPath(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArgs => return false,
    };
    defer alloc.free(host_path);
    // Every OS access error means missing in Pi's path-utils.js. The guarded
    // open still enforces the native security floor, after authorization.
    // `Dir.access` panics on Windows in this std (`INVALID_INFO_CLASS`), so the
    // probe opens instead and counts a directory as present.
    return iog.pathExistsAbsolute(host_path);
}

pub const Opts = struct {
    alloc: std.mem.Allocator,
    max_bytes: usize,
    now_ms: i64 = 0,
    /// The box a picture has to fit before it enters the request
    /// (`ctx.model.inputLimits.images.resize`). Null keeps Pi's own defaults.
    image_resize: ?pi_image.Options = null,
};
pub const Handler = struct {
    alloc: std.mem.Allocator,
    max_bytes: usize,
    now_ms: i64,
    /// The resize profile of the model this run talks to.
    image_resize: ?pi_image.Options = null,
    pub fn init(opts: Opts) Handler {
        return .{
            .alloc = opts.alloc,
            .max_bytes = opts.max_bytes,
            .now_ms = opts.now_ms,
            .image_resize = opts.image_resize,
        };
    }
    pub fn run(self: Handler, call: tools.Call, sink: *tools.Sink) Err!tools.Result {
        return self.runInternal(call, sink) catch |e| switch (e) {
            error.WriteFailed => error.OutOfMemory,
            error.Cancelled => if (piContext(call) != null) abortedResult(self.alloc, call, self.now_ms, self.max_bytes) else error.Cancelled,
            else => |other| other,
        };
    }
    fn runInternal(self: Handler, call: tools.Call, _: *tools.Sink) (Err || error{WriteFailed})!tools.Result {
        if (call.kind != .read or std.meta.activeTag(call.args) != .read) return error.KindMismatch;
        const args = call.args.read;
        // A Pi profile run reads as Pi's `read` does: the path is resolved against the working directory
        // the way Pi resolves it, and what Node would report is reported in Node's words.
        const pi = piContext(call);
        if (pi != null) try checkCancel(call);
        if (pi != null and call.hasPiRootNaN()) return failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, try self.alloc.dupe(u8, "Cannot read properties of undefined (reading 'replace')"));
        var target: ?pi_exec.Target = null;
        defer if (target) |t| t.deinit(self.alloc);
        if (pi) |p| {
            target = pi_exec.targetOf(self.alloc, args.path, if (args.pi) |resolved| resolved.abs else null, call.context.?.cwd, p.home) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoCwd => return error.Io,
                error.UnsupportedFileUrlAuthority => return error.UnsupportedFileUrlAuthority,
            };
        } else if (args.path.len == 0) return error.InvalidArgs;
        if (target) |t| if (std.mem.indexOfScalar(u8, t.abs, 0) != null) return failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, try pi_exec.nulError(self.alloc, "path", t.abs));
        if (args.offset) |n| if (!std.math.isFinite(n)) return error.InvalidArgs;
        if (args.limit) |n| if (!std.math.isFinite(n)) return error.InvalidArgs;
        try checkCancel(call);
        // The loop has already selected and authorized read_target, including
        // a missing original. Never probe aliases again after that decision.
        const authorized: ?[]const u8 = if (pi != null) if (call.read_target) |frozen| frozen.abs else null else null;
        if (authorized == null) {
            // Standalone Pi calls own their Target, unlike the loop's borrowed
            // selection. Preserve their preceding owned-selector lifetime:
            // replace abs before host encoding/open and later result work.
            if (target) |*t| {
                var probe_alloc = self.alloc;
                const selected = try resolveReadPath(self.alloc, t.abs, .{ .context = &probe_alloc, .exists = readPathExists, .cancel = call.cancel });
                self.alloc.free(t.abs);
                t.abs = selected;
                t.open = selected;
            }
        }
        // Selection may have observed an abort on its last probe.
        if (pi != null) try checkCancel(call);
        // The working directory itself: Node opens it and fails to read it.
        if (target) |t| if (t.is_root) return try failedResult(self.alloc, call, self.now_ms, self.max_bytes, .io, try pi_exec.nodeError(self.alloc, "EISDIR", "read", null));
        const host_path = if (target) |t| try pi_exec.hostPath(self.alloc, authorized orelse t.abs) else null;
        defer if (host_path) |p| self.alloc.free(p);
        const file = path_guard.openFileMode(self.alloc, host_path orelse args.path, .{ .mode = .read_only }, pi == null) catch |e| {
            if (target) |t| if (try self.piFailure(call, e, "access", t.abs)) |res| return res;
            return shared.mapFsErr(e);
        };
        defer file.close(iog.get());
        const raw = iog.readFileAllocHandle(self.alloc, file, if (pi != null) pi_exec.max_file_bytes else std.math.maxInt(usize)) catch |e| {
            if (target) |t| if (try self.piFailure(call, e, "read", t.abs)) |res| return res;
            return shared.mapFsErr(e);
        };
        defer self.alloc.free(raw);
        try checkCancel(call);
        if (pi) |p| if (pi_exec.detectImageMime(raw[0..@min(raw.len, 4100)])) |mime| return self.imageResult(call, p, mime, raw);
        const text = try decodeText(self.alloc, raw);
        defer self.alloc.free(text);
        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        defer lines.deinit(self.alloc);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| try lines.append(self.alloc, line);
        const total: f64 = @floatFromInt(lines.items.len);
        const start = @max(0, (args.offset orelse 1) - 1);
        if (start >= total) {
            const message = try std.fmt.allocPrint(self.alloc, "Offset {d} is beyond end of file ({d} lines total)", .{args.offset.?, lines.items.len});
            return failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, message);
        }
        const from: usize = @intFromFloat(@trunc(start));
        const end = if (args.limit) |limit| @min(start + limit, total) else total;
        // JavaScript Array.slice clamps its truncated (possibly negative) end.
        const to_value = if (end < 0) @max(total + @trunc(end), 0) else @min(@trunc(end), total);
        const to: usize = @intFromFloat(to_value);
        const selected = try std.mem.join(self.alloc, "\n", lines.items[from..@max(from, to)]);
        defer self.alloc.free(selected);
        const trunc = truncate(selected, @min(self.max_bytes, 50 * 1024));
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        if (trunc.firstLineExceedsLimit) {
            const size = try formatSize(self.alloc, lines.items[from].len);
            defer self.alloc.free(size);
            const cap = try formatSize(self.alloc, trunc.maxBytes);
            defer self.alloc.free(cap);
            try out.writer.print("[Line {d} is {s}, exceeds {s} limit. Use bash: sed -n '{d}p' {s} | head -c {d}]", .{start + 1, size, cap, start + 1, if (args.pi) |resolved| resolved.shown else args.path, trunc.maxBytes});
        } else {
            try out.writer.writeAll(trunc.content);
            if (trunc.truncated) {
                const last = start + @as(f64, @floatFromInt(trunc.outputLines));
                try out.writer.print("\n\n[Showing lines {d}-{d} of {d}", .{start + 1, last, lines.items.len});
                if (std.mem.eql(u8, trunc.truncatedBy.?, "bytes")) {
                    const cap = try formatSize(self.alloc, trunc.maxBytes);
                    defer self.alloc.free(cap);
                    try out.writer.print(" ({s} limit)", .{cap});
                }
                try out.writer.print(". Use offset={d} to continue.]", .{last + 1});
            } else if (args.limit != null and start + (end - start) < total) {
                try out.writer.print("\n\n[{d} more lines in file. Use offset={d} to continue.]", .{total - end, end + 1});
            }
        }
        var keep = @min(self.max_bytes, out.written().len);
        while (keep > 0 and keep < out.written().len and out.written()[keep] & 0xc0 == 0x80) keep -= 1;
        const policy_cut = keep < out.written().len;
        const chunk = try self.alloc.dupe(u8, out.written()[0..keep]);
        const policy = .{ .maxBytes = self.max_bytes, .outputBytes = keep, .totalBytes = out.written().len };
        const details = if (policy_cut and trunc.truncated)
            try std.json.Stringify.valueAlloc(self.alloc, .{ .truncation = trunc, .nativePolicyTruncation = policy }, .{})
        else if (policy_cut)
            try std.json.Stringify.valueAlloc(self.alloc, .{ .nativePolicyTruncation = policy }, .{})
        else if (trunc.truncated)
            try std.json.Stringify.valueAlloc(self.alloc, .{ .truncation = trunc }, .{})
        else null;
        // `chunk` and `details` belong to the result from the moment `buildResult` returns: a failure after
        // that point must unwind through the result's own teardown, or the allocation sweep in
        // `CB3 the Pi paths of read, write and edit unwind every allocation failure` sees a leaked `out`.
        try checkCancel(call);
        var res = shared.buildResult(self.alloc, call.id, self.now_ms, chunk, std.math.maxInt(usize), chunk.len) catch |err| {
            self.alloc.free(chunk);
            if (details) |json| self.alloc.free(json);
            return err;
        };
        errdefer shared.deinitResult(self.alloc, res);
        res.details_json = details;
        res.details_owned = details != null;
        @constCast(res.out)[0].truncated = trunc.truncated or policy_cut;
        // Pi 1.4.0's `outputSchema` for `read` (read.js:25-28) is `string | {type:"image",…}`, and
        // `toReadOutput` (read.js:35-39) takes the text *block*: Pi's display text, its truncation notice
        // included, not the whole file. Built only for a Pi profile run — the native path has no
        // `structuredContent` concept and must not pay for a second copy of the output.
        if (pi != null) {
            res.structured_json = try std.json.Stringify.valueAlloc(self.alloc, std.json.Value{ .string = out.written() }, .{});
            res.structured_owned = true;
        }
        return res;
    }
    pub fn deinitResult(self: Handler, res: tools.Result) void { shared.deinitResult(self.alloc, res); }

    /// A file system error as Node reports it in Pi's `read`, or null when pz keeps its own reading of
    /// the error (a refusal of its path policy, for one). `syscall` is the Node call that failed.
    fn piFailure(self: Handler, call: tools.Call, err: anyerror, syscall: []const u8, abs: []const u8) (Err || error{WriteFailed})!?tools.Result {
        const text = switch (err) {
            error.FileNotFound, error.NotDir => blk: {
                const host_abs = try pi_exec.hostPath(self.alloc, abs);
                defer self.alloc.free(host_abs);
                break :blk try pi_exec.nodeError(self.alloc, "ENOENT", syscall, host_abs);
            },
            error.IsDir => try pi_exec.nodeError(self.alloc, "EISDIR", "read", null),
            else => return null,
        };
        return try failedResult(self.alloc, call, self.now_ms, self.max_bytes, .not_found, text);
    }

    /// Pi's answer for an image file: a text note and the image itself (`read.js`, `image-process.js`,
    /// `image-resize-core.js`).
    ///
    /// Every picture is decoded first, as Pi decodes it. One inside the model's limits is sent as it
    /// is; one that has to shrink is scaled into the model's box
    /// (`ctx.model.inputLimits.images.resize`, `read.js:87-90`). pz does that for PNG, JPEG, GIF
    /// and WebP (`pi_image.zig`), and says so in Pi's words when it cannot (a file it cannot
    /// decode, a picture that cannot be made small enough).
    fn imageResult(self: Handler, call: tools.Call, pi: tools.Call.Context.Pi, mime: []const u8, raw: []const u8) (Err || error{WriteFailed})!tools.Result {
        const note = "[Current model does not support images. The image will be omitted from this request.]";
        const opts = self.image_resize orelse pi_image.Options{};
        const outcome = try pi_image.prepare(self.alloc, mime, raw, opts);
        var prepared: ?pi_image.Prepared = null;
        defer if (prepared) |*p| p.deinit(self.alloc);
        var text: std.Io.Writer.Allocating = .init(self.alloc);
        defer text.deinit();
        switch (outcome) {
            .ok => |p| {
                prepared = p;
                try text.writer.print("Read image file [{s}]", .{p.mime_type});
                // `formatDimensionNote` (`image-resize.js`): the model is told how the picture it
                // sees maps onto the picture on disk.
                if (p.resized) {
                    const dimension = try pi_image.dimensionNote(self.alloc, p.original_width, p.original_height, p.width, p.height);
                    defer self.alloc.free(dimension);
                    try text.writer.print("\n{s}", .{dimension});
                }
            },
            .failed => |why| {
                try text.writer.print("Read image file [{s}]", .{mime});
                try text.writer.print("\n{s}", .{why.text()});
            },
        }
        if (!pi.image_input) try text.writer.print("\n{s}", .{note});
        const chunk = try self.alloc.dupe(u8, text.written());
        var res = shared.buildResult(self.alloc, call.id, self.now_ms, chunk, std.math.maxInt(usize), chunk.len) catch |err| {
            self.alloc.free(chunk);
            return err;
        };
        errdefer shared.deinitResult(self.alloc, res);
        // The base64 payload of the picture, once: the image part and the structured value carry
        // the same bytes. The result owns them from here.
        var encoded: ?[]u8 = null;
        if (prepared) |p| {
            const encoder = std.base64.standard.Encoder;
            const data = try self.alloc.alloc(u8, encoder.calcSize(p.data.len));
            errdefer self.alloc.free(data);
            _ = encoder.encode(data, p.data);
            const images = try self.alloc.alloc(tools.Result.Image, 1);
            errdefer self.alloc.free(images);
            const mime_copy = try self.alloc.dupe(u8, p.mime_type);
            errdefer self.alloc.free(mime_copy);
            images[0] = .{ .mime_type = mime_copy, .data = data };
            res.images = images;
            res.images_owned = true;
            encoded = data;
        }
        // `toReadOutput` (read.js:33-38): an image block becomes `{type:"image", data, mimeType, note}` with
        // the text block as `note`; without one (a refusal, or an image pz cannot inline) the text is the
        // structured value, exactly as `readOutputSchema`'s `string` arm (read.js:25-28) says.
        var structured: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer structured.deinit();
        if (encoded) |data| {
            try structured.writer.writeAll("{\"type\":\"image\",\"data\":");
            try pi_args.writeJsonString(&structured.writer, data);
            try structured.writer.writeAll(",\"mimeType\":");
            try pi_args.writeJsonString(&structured.writer, prepared.?.mime_type);
            try structured.writer.writeAll(",\"note\":");
            try pi_args.writeJsonString(&structured.writer, text.written());
            try structured.writer.writeByte('}');
        } else {
            try pi_args.writeJsonString(&structured.writer, text.written());
        }
        res.structured_json = try structured.toOwnedSlice();
        res.structured_owned = true;
        return res;
    }
};

fn piContext(call: tools.Call) ?tools.Call.Context.Pi {
    const context = call.context orelse return null;
    return context.pi;
}

/// Pi read.js:45,51; write.js:41; edit.js:103. A thrown abort is an error tool result.
pub fn abortedResult(alloc: std.mem.Allocator, call: tools.Call, now_ms: i64, max_bytes: usize) error{OutOfMemory}!tools.Result {
    return failedResult(alloc, call, now_ms, max_bytes, .exec, try alloc.dupe(u8, "Operation aborted"));
}

fn checkCancel(call: tools.Call) error{Cancelled}!void {
    if (call.cancel) |cancel| if (cancel.isCanceled()) return error.Cancelled;
}

const Truncation = struct {
    content: []const u8,
    truncated: bool,
    truncatedBy: ?[]const u8,
    totalLines: usize,
    totalBytes: usize,
    outputLines: usize,
    outputBytes: usize,
    lastLinePartial: bool = false,
    firstLineExceedsLimit: bool = false,
    maxLines: usize = 2000,
    maxBytes: usize,
};

fn truncate(text: []const u8, max_bytes: usize) Truncation {
    const count = if (text.len == 0) 0 else std.mem.count(u8, text, "\n") + @as(usize, @intFromBool(!std.mem.endsWith(u8, text, "\n")));
    var result: Truncation = .{ .content = text, .truncated = false, .truncatedBy = null, .totalLines = count, .totalBytes = text.len, .outputLines = count, .outputBytes = text.len, .maxBytes = max_bytes };
    if (count <= result.maxLines and text.len <= max_bytes) return result;
    result.content = "";
    result.truncated = true;
    result.truncatedBy = "lines";
    result.outputLines = 0;
    result.outputBytes = 0;
    const first_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    if (first_end > max_bytes) { result.firstLineExceedsLimit = true; result.truncatedBy = "bytes"; return result; }
    var start: usize = 0;
    while (result.outputLines < count and result.outputLines < result.maxLines) {
        const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |pos| pos else text.len;
        if (end > max_bytes) { result.truncatedBy = "bytes"; break; }
        result.outputLines += 1;
        result.outputBytes = end;
        start = @min(end + 1, text.len);
    }
    result.content = text[0..result.outputBytes];
    if (result.outputLines >= result.maxLines) result.truncatedBy = "lines";
    return result;
}

fn formatSize(alloc: std.mem.Allocator, n: usize) ![]u8 {
    var buf: [32]u8 = undefined;
    return alloc.dupe(u8, pi_exec.formatSize(&buf, n));
}

const replacement = "\xef\xbf\xbd";

const Utf8Unit = struct {
    /// Bytes consumed from `raw` (at least one).
    input: usize,
    /// Bytes written to the output.
    output: usize,
    replacement: bool,
};

/// One UTF-8 decode step of Node's `Buffer.toString("utf-8")`: a valid
/// sequence, or the maximal malformed prefix replaced by U+FFFD.
fn utf8Unit(raw: []const u8, i: usize) Utf8Unit {
    const n = std.unicode.utf8ByteSequenceLength(raw[i]) catch
        return .{ .input = 1, .output = replacement.len, .replacement = true };
    var valid: usize = 1;
    while (valid < n and i + valid < raw.len) : (valid += 1) {
        const b = raw[i + valid];
        if (b < 0x80 or b > 0xbf) break;
        if (valid == 1 and ((raw[i] == 0xe0 and b < 0xa0) or (raw[i] == 0xed and b > 0x9f) or (raw[i] == 0xf0 and b < 0x90) or (raw[i] == 0xf4 and b > 0x8f))) break;
    }
    if (valid != n) return .{ .input = valid, .output = replacement.len, .replacement = true };
    _ = std.unicode.utf8Decode(raw[i..][0..n]) catch
        return .{ .input = 1, .output = replacement.len, .replacement = true };
    return .{ .input = n, .output = n, .replacement = false };
}

/// Node Buffer.toString("utf-8"): replace each malformed maximal prefix with U+FFFD.
///
/// The decoded size is measured first and allocated once. Growing an
/// `ArrayList` tries `resize` before `alloc`, and an in-place resize is not an
/// allocation, so the allocation count would depend on the heap layout.
pub fn decodeText(alloc: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    var size: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const unit = utf8Unit(raw, i);
        size += unit.output;
        i += unit.input;
    }
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    var at: usize = 0;
    i = 0;
    while (i < raw.len) {
        const unit = utf8Unit(raw, i);
        if (unit.replacement) {
            @memcpy(out[at..][0..replacement.len], replacement);
        } else {
            @memcpy(out[at..][0..unit.output], raw[i..][0..unit.input]);
        }
        at += unit.output;
        i += unit.input;
    }
    std.debug.assert(at == size);
    return out;
}

test "ttbrf standalone selector cancellation precedes and interrupts probes" {
    const Probe = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        aborted: bool,
        calls: usize = 0,
        fn canceled(self: *@This()) bool { return self.aborted; }
        fn exists(context: ?*anyopaque, _: []const u8) Err!bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            self.aborted = true;
            return self.calls > 1;
        }
    };
    for ([_]bool{ false, true }) |already| {
        var probe: Probe = .{ .aborted = already };
        const result = selectReadPathWith(std.testing.allocator, "/synthetic/it's.txt", .{ .context = &probe, .exists = Probe.exists, .cancel = &probe.cancel_src });
        if (result) |selected| {
            if (selected) |path| std.testing.allocator.free(path);
            return error.CancellationIgnored;
        } else |err| try std.testing.expectEqual(error.Cancelled, err);
        try std.testing.expectEqual(@as(usize, if (already) 0 else 1), probe.calls);
    }
}

test "ttbrf selector access exceptions mean missing but resource errors propagate" {
    const Probe = struct {
        failure: Err,
        calls: usize = 0,
        none: bool = false,
        fn exists(context: ?*anyopaque, path: []const u8) Err!bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            if (self.calls == 1 or self.none) return self.failure;
            return std.mem.endsWith(u8, path, "it\u{2019}s.txt");
        }
    };
    const a = std.testing.allocator;
    for ([_]Err{ error.Denied, error.Io, error.NotFound, error.InvalidArgs }) |err| {
        var probe: Probe = .{ .failure = err };
        const selected = try selectReadPathWith(a, "/synthetic/it's.txt", .{ .context = &probe, .exists = Probe.exists });
        defer if (selected) |path| a.free(path);
        try std.testing.expectEqualStrings("/synthetic/it\u{2019}s.txt", selected orelse "missing");
        try std.testing.expectEqual(@as(usize, 2), probe.calls);
        var missing: Probe = .{ .failure = err, .none = true };
        const original = try resolveReadPath(a, "/synthetic/it's.txt", .{ .context = &missing, .exists = Probe.exists });
        defer a.free(original);
        try std.testing.expectEqualStrings("/synthetic/it's.txt", original);
    }
    for ([_]Err{ error.OutOfMemory, error.Cancelled }) |err| {
        var probe: Probe = .{ .failure = err };
        try std.testing.expectError(err, selectReadPathWith(a, "/synthetic/it's.txt", .{ .context = &probe, .exists = Probe.exists }));
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
    }
}

test "ttbrf selector original has one probe and no variant allocation" {
    const Probe = struct {
        calls: usize = 0,
        fn exists(context: ?*anyopaque, _: []const u8) Err!bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return true;
        }
    };
    var probe: Probe = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const selected = try selectReadPathWith(failing.allocator(), "/synthetic/d'\u{e9}cran AM.png", .{ .context = &probe, .exists = Probe.exists });
    try std.testing.expect(selected == null);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(!failing.has_induced_failure);
}

test "read handler denies hardlinked file" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "secret\n" });
    try tmp.dir.hardLink("base.txt", tmp.dir, "alias.txt", iog.get(), .{});

    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 64,
    });
    try std.testing.expectError(error.Denied, handler.run(.{
        .id = "c-link",
        .kind = .read,
        .args = .{
            .read = .{ .path = "alias.txt" },
        },
        .src = .model,
        .at_ms = 0,
    }, sink));
}

// Takes ownership of message, including allocation-failure paths. The failed
// message aliases its owned output chunk, so the standard Result teardown frees it.
pub fn failedResult(alloc: std.mem.Allocator, call: tools.Call, now_ms: i64, max_bytes: usize, kind: tools.Result.ErrKind, message: []u8) std.mem.Allocator.Error!tools.Result {
    const keep = cappedLength(message, max_bytes);
    errdefer alloc.free(message);
    const chunk = message[0..keep];
    var res = try shared.buildResult(alloc, call.id, now_ms, chunk, std.math.maxInt(usize), chunk.len);
    res.final = .{ .failed = .{ .kind = kind, .msg = chunk } };
    @constCast(res.out)[0].truncated = chunk.len < message.len;
    @constCast(res.out)[0].backing = message;
    return res;
}

/// Consumes an owned message and shortens its visible slice at a UTF-8 boundary.
/// The backing allocation is retained by callers through Output.backing.
pub fn cappedLength(message: []const u8, max_bytes: usize) usize {
    var keep = @min(message.len, max_bytes);
    while (keep > 0 and keep < message.len and message[keep] & 0xc0 == 0x80) keep -= 1;
    return keep;
}
