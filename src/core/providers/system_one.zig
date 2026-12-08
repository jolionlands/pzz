//! Port of pi-ai 1.4.0 `dist/api/system-one-shared.js`,
//! `dist/api/typesafe-system-one.js` and
//! `dist/api/cloudflare-workers-ai-system-one.js`: the two System One classifier
//! dialects, for a Pi-profile run (P-30a).
//!
//! Both dialects run one protocol, so pi shares one function and varies the
//! transport. In pi's order:
//!
//!   * `wireRequest` — `{ state, questions }`, where a public `bool` question is
//!     sent as the wire type `noul` (a `{...question, type: "noul"}` spread, so
//!     the question's own fields keep their order).
//!   * `addImages` — the four image modes. TypeSafe's own service and Cloudflare's
//!     third-party models take System One `assets` (`<image-N>` names prefixed to
//!     the state, `{ type, format, data_base64 }`); TypeSafe behind OpenRouter
//!     takes `image_url` parts in front of the state; Cloudflare's own `clef`
//!     models take an `images` list of data URLs. TypeSafe's `assets` route is
//!     experimental and needs the `TypeSafe-Danger-Zone-Images` opt-in header.
//!   * The body — `{ model, ...request }` for TypeSafe, `{ model, input: request }`
//!     for Cloudflare, with their endpoints `systemone` and `run`.
//!   * `output` — TypeSafe's reply is the payload itself; Cloudflare's is the
//!     Workers AI envelope, either the answer under `result` (a Cloudflare-hosted
//!     model) or a run record under `result.result` with `state: "Completed"` (a
//!     third-party model), and `success: false` carrying an `errors` list.
//!   * `parseAnswers` — the answers are an id-keyed object with the same
//!     `choice`/`score`/`noul` shapes, decoded in the context's question order.
//!
//! Not modelled here:
//!   * The transport (`postClassifierRequest`'s bearer auth, retries, timeout and
//!     hooks), and with it the image opt-in *header*: `sendsImageOptInHeader`
//!     reports whether it belongs on the request, the client attaches it.
//!   * `assets` keeps the order the images were given, so a state whose own JSON
//!     names the same `<image-N>` keys is not re-ordered against them.
//!   * The endpoint is built by concatenation rather than `new URL`, so a base
//!     URL carrying a query or a default port is sent as written (the same note
//!     as `pi_messages.zig`).
//!
//! Every function allocates from `a`; pass an arena.
const std = @import("std");
const classifier = @import("classifier.zig");
const models_json = @import("models_json.zig");
const jstext = @import("../jstext.zig");
const pi_args = @import("../tools/pi_args.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const Context = classifier.Context;
const Question = classifier.Question;

/// pi's two System One dialects.
pub const Transport = enum {
    /// TypeSafe's own service, and OpenRouter serving the same protocol.
    typesafe,
    /// Cloudflare Workers AI's model REST endpoint.
    cloudflare,

    /// `model.api`: the dialect id the transport serves.
    pub fn dialectId(self: Transport) []const u8 {
        return switch (self) {
            .typesafe => typesafe_dialect,
            .cloudflare => cloudflare_dialect,
        };
    }

    /// `transport.label`: the name in every refusal.
    pub fn labelText(self: Transport) []const u8 {
        return switch (self) {
            .typesafe => typesafe_label,
            .cloudflare => cloudflare_label,
        };
    }
};

pub const typesafe_dialect = "typesafe-system-one";
pub const cloudflare_dialect = "cloudflare-workers-ai-system-one";
pub const typesafe_label = "System One API";
pub const cloudflare_label = "Cloudflare Workers AI";

/// `IMAGE_OPT_IN_HEADERS`: TypeSafe's opt-in for its experimental image input.
pub const image_opt_in_header = "TypeSafe-Danger-Zone-Images";
/// The opt-in header's value.
pub const image_opt_in_value = "true";

/// `ASSET_FORMATS`: the image types System One `assets` accept.
/// `DATA_URL_TYPES`: the types the data-URL list accepts.
/// `MAX_DATA_URL_IMAGES`: the most images that list takes.
pub const max_data_url_images: usize = 4;

/// How a transport takes images.
pub const ImageInput = enum {
    /// `<image-N>` names in the state and `{ type, format, data_base64 }` assets.
    assets,
    /// A data URL list beside the state (`clef`).
    images,
    /// `image_url` parts in front of the state (OpenRouter).
    state_image_urls,
};

/// `model.compat`'s image fields: they override what the transport detects.
pub const Compat = struct {
    image_input: ?ImageInput = null,
    send_image_opt_in_header: ?bool = null,
};

/// The model a request is written for.
pub const Spec = struct {
    /// `model.id`.
    id: []const u8,
    /// `model.provider`: OpenRouter is detected by it as well as by host.
    provider: []const u8 = "",
    /// `model.baseUrl`. The caller builds the URL; the body does not carry it.
    base_url: []const u8 = "",
    /// `model.input.includes("image")`: a model that cannot see refuses images.
    image_input: bool = false,
    /// `model.compat`.
    compat: Compat = .{},
};

/// `specFromTarget`: the model settings a `models.json` entry resolved to.
pub fn specFromTarget(provider_name: []const u8, model_id: []const u8, target: models_json.ModelTarget) Spec {
    var spec = Spec{ .id = model_id, .provider = provider_name, .base_url = target.base_url };
    if (target.model) |m| spec.image_input = m.modelSupports("image");
    if (target.compat.get("imageInput")) |value| {
        if (value == .string) spec.compat.image_input = parseImageInput(value.string);
    }
    if (target.compat.get("sendImageOptInHeader")) |value| {
        if (value == .bool) spec.compat.send_image_opt_in_header = value.bool;
    }
    return spec;
}

fn parseImageInput(text: []const u8) ?ImageInput {
    if (std.mem.eql(u8, text, "assets")) return .assets;
    if (std.mem.eql(u8, text, "images")) return .images;
    if (std.mem.eql(u8, text, "state-image-urls")) return .state_image_urls;
    return null;
}

/// What the transport does with images, after `model.compat` has its say.
pub const Resolved = struct { image_input: ImageInput, send_image_opt_in_header: bool };

/// `detectCompat` and the `model.compat?.field ?? detected.field` resolution.
pub fn resolve(t: Transport, spec: Spec) Resolved {
    const detected: Resolved = switch (t) {
        .typesafe => blk: {
            const openrouter = std.mem.eql(u8, spec.provider, "openrouter") or std.mem.indexOf(u8, spec.base_url, "openrouter.ai") != null;
            break :blk if (openrouter)
                .{ .image_input = .state_image_urls, .send_image_opt_in_header = false }
            else
                .{ .image_input = .assets, .send_image_opt_in_header = true };
        },
        .cloudflare => blk: {
            const clef = std.mem.startsWith(u8, spec.id, "@cf/cloudflare/clef");
            break :blk .{ .image_input = if (clef) .images else .assets, .send_image_opt_in_header = false };
        },
    };
    return .{
        .image_input = spec.compat.image_input orelse detected.image_input,
        .send_image_opt_in_header = spec.compat.send_image_opt_in_header orelse detected.send_image_opt_in_header,
    };
}

/// Whether this transport's image route asks for TypeSafe's opt-in header. pi
/// attaches it only when the request adds images, so the caller gates it on the
/// same condition.
pub fn sendsImageOptInHeader(t: Transport, spec: Spec) bool {
    return resolve(t, spec).send_image_opt_in_header;
}

pub const Error = error{ OutOfMemory, InvalidValue, OutputLimit, BadImage, TooManyImages };

/// What the internal writers can return: a classifier error or the allocating
/// writer's own failure.
const WriteError = classifier.Error || Writer.Error;

fn narrow(err: WriteError) Error {
    return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidValue => error.InvalidValue,
        error.OutputLimit => error.OutputLimit,
    };
}

/// The endpoint pi posts to: `systemone` beside the TypeSafe base URL and `run`
/// beside the Workers AI one, both with the trailing slashes stripped.
pub fn endpoint(a: Allocator, t: Transport, base_url: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, base_url, "/"), switch (t) {
        .typesafe => "systemone",
        .cloudflare => "run",
    } });
}

// ── The request body ──────────────────────────────────────────────────

/// The body pi's `classify` posts: `{ model, state, questions }` and the images
/// for TypeSafe, `{ model, input: { state, questions } }` for Cloudflare.
pub fn writeBody(a: Allocator, t: Transport, spec: Spec, context: Context) Error![]u8 {
    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    if (try imageRefusal(a, t, spec, context)) |_| return error.BadImage;
    w.writeAll("{\"model\":") catch return error.OutOfMemory;
    pi_args.writeJsonString(w, spec.id) catch return error.OutOfMemory;
    if (t == .cloudflare) {
        w.writeAll(",\"input\":{") catch return error.OutOfMemory;
        try writeRequest(a, t, spec, context, w);
        w.writeAll("}}") catch return error.OutOfMemory;
    } else {
        w.writeByte(',') catch return error.OutOfMemory;
        try writeRequest(a, t, spec, context, w);
        w.writeByte('}') catch return error.OutOfMemory;
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// `wireRequest` and `addImages` together: `state`, `questions`, then whatever
/// the image mode adds.
fn writeRequest(a: Allocator, t: Transport, spec: Spec, context: Context, w: *Writer) Error!void {
    const resolved = resolve(t, spec);
    const with_images = context.images.len != 0;
    w.writeAll("\"state\":") catch return error.OutOfMemory;
    try writeState(a, resolved.image_input, context, with_images, w);
    w.writeAll(",\"questions\":{") catch return error.OutOfMemory;
    for (context.questions, 0..) |named, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        pi_args.writeJsonString(w, named.id) catch return error.OutOfMemory;
        w.writeByte(':') catch return error.OutOfMemory;
        try writeQuestion(w, named.question);
    }
    w.writeByte('}') catch return error.OutOfMemory;
    if (!with_images) return;
    switch (resolved.image_input) {
        .assets => {
            w.writeAll(",\"assets\":{") catch return error.OutOfMemory;
            for (context.images, 0..) |image, i| {
                if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                const name = std.fmt.allocPrint(a, "<image-{d}>", .{i + 1}) catch return error.OutOfMemory;
                pi_args.writeJsonString(w, name) catch return error.OutOfMemory;
                w.writeAll(":{\"type\":\"image\",\"format\":") catch return error.OutOfMemory;
                pi_args.writeJsonString(w, assetFormat(image.mime_type) orelse return error.BadImage) catch return error.OutOfMemory;
                w.writeAll(",\"data_base64\":") catch return error.OutOfMemory;
                pi_args.writeJsonString(w, image.data) catch return error.OutOfMemory;
                w.writeByte('}') catch return error.OutOfMemory;
            }
            w.writeByte('}') catch return error.OutOfMemory;
        },
        .images => {
            w.writeAll(",\"images\":[") catch return error.OutOfMemory;
            for (context.images, 0..) |image, i| {
                if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                const url = std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ image.mime_type, image.data }) catch return error.OutOfMemory;
                pi_args.writeJsonString(w, url) catch return error.OutOfMemory;
            }
            w.writeByte(']') catch return error.OutOfMemory;
        },
        .state_image_urls => {},
    }
}

/// `assets` mixes every image in front of the state by name; `state-image-urls`
/// puts `image_url` parts there; the data-URL mode leaves the state alone.
fn writeState(a: Allocator, mode: ImageInput, context: Context, with_images: bool, w: *Writer) Error!void {
    if (!with_images or mode == .images) {
        classifier.writeValue(w, context.state, null) catch |err| return narrow(err);
        return;
    }
    w.writeByte('[') catch return error.OutOfMemory;
    for (context.images, 0..) |image, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        switch (mode) {
            .assets => {
                const name = std.fmt.allocPrint(a, "<image-{d}>", .{i + 1}) catch return error.OutOfMemory;
                pi_args.writeJsonString(w, name) catch return error.OutOfMemory;
            },
            .state_image_urls => {
                const url = std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ image.mime_type, image.data }) catch return error.OutOfMemory;
                w.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":") catch return error.OutOfMemory;
                pi_args.writeJsonString(w, url) catch return error.OutOfMemory;
                w.writeAll("}}") catch return error.OutOfMemory;
            },
            // The data-URL mode never reaches here: `writeState` returned above
            // when the mode is `.images`.
            .images => unreachable,
        }
    }
    w.writeByte(',') catch return error.OutOfMemory;
    classifier.writeValue(w, context.state, null) catch |err| return narrow(err);
    w.writeByte(']') catch return error.OutOfMemory;
}

fn assetFormat(mime_type: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, mime_type, "image/png")) return "png";
    if (std.mem.eql(u8, mime_type, "image/jpeg")) return "jpeg";
    return null;
}

fn dataUrlType(mime_type: []const u8) bool {
    return std.mem.eql(u8, mime_type, "image/png") or std.mem.eql(u8, mime_type, "image/jpeg") or std.mem.eql(u8, mime_type, "image/webp");
}

/// `addImages`' refusals, and the `model.input` check in front of them: the text
/// pi reports in-band, or null when the images are sent as they are.
pub fn imageRefusal(a: Allocator, t: Transport, spec: Spec, context: Context) Allocator.Error!?[]const u8 {
    if (context.images.len == 0) return null;
    const resolved = resolve(t, spec);
    if (!spec.image_input) {
        return try std.fmt.allocPrint(a, "{s} does not support image input for {s}", .{ t.labelText(), spec.id });
    }
    switch (resolved.image_input) {
        .images => {
            if (context.images.len > max_data_url_images) {
                return try std.fmt.allocPrint(a, "{s} accepts at most {d} images for {s}, got {d}", .{ t.labelText(), max_data_url_images, spec.id, context.images.len });
            }
            for (context.images) |image| {
                if (!dataUrlType(image.mime_type)) {
                    return try std.fmt.allocPrint(a, "{s} accepts PNG, JPEG, and WebP images for {s}, got {s}", .{ t.labelText(), spec.id, image.mime_type });
                }
            }
        },
        .assets => for (context.images) |image| {
            if (assetFormat(image.mime_type) == null) {
                return try std.fmt.allocPrint(a, "{s} accepts PNG and JPEG images for {s}, got {s}", .{ t.labelText(), spec.id, image.mime_type });
            }
        },
        .state_image_urls => {},
    }
    return null;
}

/// `wireRequest`'s questions: a `bool` question is sent as `noul`.
fn writeQuestion(w: *Writer, question: Question) Error!void {
    switch (question) {
        .choice => |choice| {
            writeHead(w, "choice", choice.instructions) catch return error.OutOfMemory;
            w.writeAll(",\"criteria\":{") catch return error.OutOfMemory;
            for (choice.criteria, 0..) |criterion, i| {
                if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                pi_args.writeJsonString(w, criterion.value) catch return error.OutOfMemory;
                w.writeByte(':') catch return error.OutOfMemory;
                if (criterion.description) |description| {
                    if (description.len != 0) {
                        pi_args.writeJsonString(w, description) catch return error.OutOfMemory;
                    } else w.writeAll("null") catch return error.OutOfMemory;
                } else w.writeAll("null") catch return error.OutOfMemory;
            }
            w.writeAll("}}") catch return error.OutOfMemory;
        },
        .score => |score| {
            writeHead(w, "score", score.instructions) catch return error.OutOfMemory;
            w.writeAll(",\"criteria\":[") catch return error.OutOfMemory;
            for (score.levels, 0..) |level, i| {
                if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                pi_args.writeJsonString(w, level) catch return error.OutOfMemory;
            }
            w.writeAll("]}") catch return error.OutOfMemory;
        },
        .bool => |yes_no| {
            writeHead(w, "noul", yes_no.instructions) catch return error.OutOfMemory;
            w.writeAll(",\"criteria\":{") catch return error.OutOfMemory;
            var first = true;
            if (yes_no.true_meaning) |meaning| {
                if (meaning.len != 0) {
                    w.writeAll("\"true\":") catch return error.OutOfMemory;
                    pi_args.writeJsonString(w, meaning) catch return error.OutOfMemory;
                    first = false;
                }
            }
            if (yes_no.false_meaning) |meaning| {
                if (meaning.len != 0) {
                    if (!first) w.writeByte(',') catch return error.OutOfMemory;
                    w.writeAll("\"false\":") catch return error.OutOfMemory;
                    pi_args.writeJsonString(w, meaning) catch return error.OutOfMemory;
                }
            }
            w.writeAll("}}") catch return error.OutOfMemory;
        },
    }
}

/// The head of a wire question: `{ type, instructions }`. The id is the key of
/// the `questions` object, so the question itself carries no name.
fn writeHead(w: *Writer, kind: []const u8, instructions: []const u8) Writer.Error!void {
    try w.writeAll("{\"type\":\"");
    try w.writeAll(kind);
    try w.writeAll("\",\"instructions\":");
    try pi_args.writeJsonString(w, instructions);
}

// ── The reply ─────────────────────────────────────────────────────────

/// pi's `classify` reply half: the transport's `output` unwrapping, then the
/// usage (kept on a billed failure) and the answers in the context's order.
pub fn decode(a: Allocator, t: Transport, context: Context, body: Value, options: classifier.DecodeOptions) Allocator.Error!classifier.Output {
    const payload = switch (try output(a, t, body)) {
        .value => |value| value,
        .message => |message| return classifier.failed(message, options),
    };
    const usage = classifier.parseUsage(payload.object.get("usage") orelse Value{ .null = {} });
    const decoded = try parseAnswers(a, t, context, payload.object.get("answers") orelse Value{ .null = {} });
    var out = classifier.Output{ .usage = usage };
    switch (decoded) {
        .answers => |answers| out.answers = answers,
        .message => |message| {
            out = classifier.failed(message, options);
            // A request with malformed answers was still billed.
            out.usage = usage;
        },
    }
    return out;
}

/// The transport's payload or the refusal pi reports: `output` throws, so the
/// message travels beside the value.
const Payload = union(enum) { value: Value, message: []const u8 };

/// `transport.output`: TypeSafe's payload, or Cloudflare's envelope unwrapped
/// once (the answer under `result`) or twice (a completed run record).
fn output(a: Allocator, t: Transport, body: Value) Allocator.Error!Payload {
    if (!classifier.isRecord(body)) return .{ .message = try unexpected(a, t) };
    if (t == .typesafe) return .{ .value = body };
    if (body.object.get("success")) |success| {
        if (success == .bool and !success.bool) {
            return .{ .message = try cloudflareErrorMessage(a, body.object.get("errors")) };
        }
    }
    const result = body.object.get("result") orelse Value{ .null = {} };
    if (!classifier.isRecord(result)) return .{ .message = try unexpected(a, t) };
    if (result.object.get("answers") != null) return .{ .value = result };
    const state = result.object.get("state") orelse Value{ .null = {} };
    if (state != .string or !std.mem.eql(u8, state.string, "Completed")) {
        return .{ .message = try std.fmt.allocPrint(a, "{s} run did not complete (state: {s})", .{ t.labelText(), try jsText(a, state) }) };
    }
    const inner = result.object.get("result") orelse Value{ .null = {} };
    if (!classifier.isRecord(inner)) return .{ .message = try unexpected(a, t) };
    return .{ .value = inner };
}

fn unexpected(a: Allocator, t: Transport) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s} returned an unexpected response", .{t.labelText()});
}

/// `cloudflareErrorMessage`: the messages of the `errors` list, joined with `; `,
/// else the bare failure.
fn cloudflareErrorMessage(a: Allocator, errors: ?Value) Allocator.Error![]const u8 {
    if (errors) |list| {
        if (list == .array) {
            var messages: std.ArrayList([]const u8) = .empty;
            for (list.array.items) |entry| {
                if (!classifier.isRecord(entry)) continue;
                const message = entry.object.get("message") orelse continue;
                if (message != .string) continue;
                try messages.append(a, message.string);
            }
            if (messages.items.len != 0) {
                return std.fmt.allocPrint(a, "{s} error: {s}", .{ cloudflare_label, try std.mem.join(a, "; ", messages.items) });
            }
        }
    }
    return std.fmt.allocPrint(a, "{s} request failed", .{cloudflare_label});
}

/// JavaScript's `String(value)`, which the run-record refusal embeds. A number
/// JSON cannot carry is `NaN`, exactly as `String` spells it.
fn jsText(a: Allocator, value: Value) Allocator.Error![]const u8 {
    switch (value) {
        .string => |text| return text,
        .null => return "null",
        .bool => |flag| return if (flag) "true" else "false",
        .integer, .float, .number_string => {
            const number = classifier.number(value) orelse return "NaN";
            var buffer: [64]u8 = undefined;
            const text = jstext.numberText(&buffer, number) catch return "NaN";
            return a.dupe(u8, text);
        },
        .array => |array| {
            var parts: std.ArrayList([]const u8) = .empty;
            for (array.items) |item| try parts.append(a, try jsText(a, item));
            return std.mem.join(a, ",", parts.items);
        },
        .object => return "[object Object]",
    }
}

const Number = union(enum) { number: f64, message: []const u8 };
const Probabilities = union(enum) { list: []const classifier.Probability, message: []const u8 };
const Parsed = union(enum) { answer: classifier.Answer, message: []const u8 };

/// `parseAnswers`: the answers object keyed by question id, in the context's
/// question order.
fn parseAnswers(a: Allocator, t: Transport, context: Context, value: Value) Allocator.Error!classifier.AnswerResult {
    if (!classifier.isRecord(value)) return .{ .message = try std.fmt.allocPrint(a, "{s} returned an unexpected response", .{t.labelText()}) };
    const answers = try a.alloc(classifier.NamedAnswer, context.questions.len);
    for (context.questions, 0..) |named, i| {
        const answer = value.object.get(named.id) orelse Value{ .null = {} };
        if (!classifier.isRecord(answer)) {
            return .{ .message = try std.fmt.allocPrint(a, "{s} did not return an answer for {s}", .{ t.labelText(), named.id }) };
        }
        switch (try parseAnswer(a, t, named.id, named.question, answer)) {
            .answer => |parsed| answers[i] = .{ .id = named.id, .answer = parsed },
            .message => |message| return .{ .message = message },
        }
    }
    return .{ .answers = answers };
}

fn parseAnswer(a: Allocator, t: Transport, id: []const u8, question: Question, answer: Value) Allocator.Error!Parsed {
    const kind = answer.object.get("type") orelse Value{ .null = {} };
    switch (question) {
        .choice => {
            const chosen = answer.object.get("choice") orelse Value{ .null = {} };
            if (kind != .string or !std.mem.eql(u8, kind.string, "choice") or chosen != .string) {
                return .{ .message = try std.fmt.allocPrint(a, "{s} did not return a choice answer for {s}", .{ t.labelText(), id }) };
            }
            const probabilities = switch (try readProbabilities(a, t, id, answer.object.get("probabilities") orelse Value{ .null = {} })) {
                .list => |list| list,
                .message => |message| return .{ .message = message },
            };
            const confidence = switch (try readNumber(a, t, id, answer.object.get("confidence") orelse Value{ .null = {} }, "confidence")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            return .{ .answer = .{ .choice = .{ .choice = chosen.string, .probabilities = probabilities, .confidence = confidence } } };
        },
        .score => {
            if (kind != .string or !std.mem.eql(u8, kind.string, "score")) {
                return .{ .message = try std.fmt.allocPrint(a, "{s} did not return a score answer for {s}", .{ t.labelText(), id }) };
            }
            const score = switch (try readNumber(a, t, id, answer.object.get("score") orelse Value{ .null = {} }, "score")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            const confidence = switch (try readNumber(a, t, id, answer.object.get("confidence") orelse Value{ .null = {} }, "confidence")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            return .{ .answer = .{ .score = .{ .score = score, .confidence = confidence } } };
        },
        .bool => {
            if (kind != .string or !std.mem.eql(u8, kind.string, "noul")) {
                return .{ .message = try std.fmt.allocPrint(a, "{s} did not return a bool answer for {s}", .{ t.labelText(), id }) };
            }
            const probability = switch (try readNumber(a, t, id, answer.object.get("noul") orelse Value{ .null = {} }, "probability")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            return .{ .answer = .{ .bool = .{ .probability = probability } } };
        },
    }
}

fn readNumber(a: Allocator, t: Transport, id: []const u8, value: Value, what: []const u8) Allocator.Error!Number {
    const number = classifier.number(value) orelse
        return .{ .message = try classifier.invalidNumberText(a, t.labelText(), try classifier.answerField(a, what, id)) };
    return .{ .number = number };
}

fn readProbabilities(a: Allocator, t: Transport, id: []const u8, value: Value) Allocator.Error!Probabilities {
    if (!classifier.isRecord(value)) {
        return .{ .message = try std.fmt.allocPrint(a, "{s} returned invalid probabilities for {s}", .{ t.labelText(), id }) };
    }
    const list = try a.alloc(classifier.Probability, value.object.count());
    for (value.object.keys(), value.object.values(), 0..) |key, entry, i| {
        const probability = classifier.number(entry) orelse
            return .{ .message = try classifier.invalidNumberText(a, t.labelText(), try classifier.probabilityField(a, id, key)) };
        list[i] = .{ .value = key, .probability = probability };
    }
    return .{ .list = list };
}
