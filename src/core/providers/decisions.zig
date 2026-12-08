//! Port of pi-ai 1.4.0 `dist/api/openai-decisions.js`: the `openai-decisions`
//! classifier dialect, for a Pi-profile run (P-30a).
//!
//! `classify(model, context, options)` posts one JSON body to
//! `<baseUrl>/decisions` and decodes the answer list. In pi's order the body is
//! `{ model, input, questions }`:
//!
//!   * `input` is the state as JSON text; with images it becomes one user
//!     message holding the state as `input_text` and then one `input_image` data
//!     URL per image (at most 128).
//!   * `questions` names each id's Decisions type: `choice` -> `choice`
//!     (`choices` are `{ value, description }`, the description dropped when
//!     empty), `score` -> `score` (`levels` are `{ label }`), and `bool` ->
//!     `predicate`, whose wire type has no criteria field, so the meanings of
//!     true and false are appended to the instructions.
//!
//! The reply is `{ answers, usage }`: `answers` is a list keyed by `name` (the
//! question id), each entry a `choice` with `probabilities`, a `score`, or a
//! `predicate` with a probability; `usage` is `{ input_tokens, output_tokens }`.
//! A `refusal` answer, a missing answer or a malformed number is pi's in-band
//! failure, and the usage is kept because the request was billed.
//!
//! Not modelled here:
//!   * The transport — bearer auth, retries, the per-attempt timeout and the
//!     `onPayload`/`onResponse` hooks all belong to a client. The 504 no-retry
//!     rule pi attaches to this route lives with pz's other retry policies
//!     (`src/app/pi_provider_retry.zig`).
//!   * `probabilities` is a list of wire entries, so a duplicate wire value keeps
//!     both entries where JavaScript's `Object.fromEntries` would keep the last.
//!     The entries are written back in wire order, so an integer-like choice
//!     value would also keep its wire position instead of being re-sorted the way
//!     a JavaScript object's keys are.
//!   * The endpoint is built by concatenation rather than `new URL`, so a base
//!     URL carrying a query or a default port is sent as written (the same note
//!     as `pi_messages.zig`).
//!
//! Every function allocates from `a`; pass an arena.
const std = @import("std");
const classifier = @import("classifier.zig");
const models_json = @import("models_json.zig");
const pi_args = @import("../tools/pi_args.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const Context = classifier.Context;
const Question = classifier.Question;

pub const dialect_id = "openai-decisions";
pub const label = "OpenAI Decisions";

/// `MAX_IMAGES`: the endpoint accepts at most this many image parts per request.
pub const max_images: usize = 128;

pub const Error = error{ OutOfMemory, InvalidValue, OutputLimit, TooManyImages };

/// The model a request is written for: the id the body names and the base URL
/// the endpoint is built from.
pub const Spec = struct {
    /// `model.id`.
    id: []const u8,
    /// `model.baseUrl`. The caller builds the URL; the body does not carry it.
    base_url: []const u8 = "",
};

/// `specFromTarget`: the model settings a `models.json` entry resolved to.
pub fn specFromTarget(model_id: []const u8, target: models_json.ModelTarget) Spec {
    return .{ .id = model_id, .base_url = target.base_url };
}

/// The endpoint pi posts to: `new URL("decisions", \`${baseUrl}/`)` — the base
/// URL without its trailing slashes, then `/decisions`.
pub fn endpoint(a: Allocator, base_url: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, "{s}/decisions", .{std.mem.trimEnd(u8, base_url, "/")});
}

// ── The request body ──────────────────────────────────────────────────

/// The body pi's `classify` posts: `{ model, input, questions }`.
pub fn writeBody(a: Allocator, spec: Spec, context: Context) Error![]u8 {
    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("{\"model\":") catch return error.OutOfMemory;
    pi_args.writeJsonString(w, spec.id) catch return error.OutOfMemory;
    w.writeAll(",\"input\":") catch return error.OutOfMemory;
    try writeInput(a, w, context);
    w.writeAll(",\"questions\":[") catch return error.OutOfMemory;
    for (context.questions, 0..) |named, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        try writeQuestion(a, w, named.id, named.question);
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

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

/// `wireInput`: the state as JSON text, or — with images — one user message with
/// the state as `input_text` and then the images as data URLs.
fn writeInput(a: Allocator, w: *Writer, context: Context) Error!void {
    if (context.images.len > max_images) return error.TooManyImages;
    // pi builds `JSON.stringify(state)` as a string and then stringifies the
    // whole body, so the state's own JSON text is escaped once more.
    var state: Writer.Allocating = .init(a);
    defer state.deinit();
    classifier.writeValue(&state.writer, context.state, null) catch |err| return narrow(err);
    const text = state.written();
    if (context.images.len == 0) {
        pi_args.writeJsonString(w, text) catch return error.OutOfMemory;
        return;
    }
    w.writeAll("[{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":") catch return error.OutOfMemory;
    pi_args.writeJsonString(w, text) catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    for (context.images) |image| {
        w.writeAll(",{\"type\":\"input_image\",\"image_url\":") catch return error.OutOfMemory;
        const url = std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ image.mime_type, image.data }) catch return error.OutOfMemory;
        pi_args.writeJsonString(w, url) catch return error.OutOfMemory;
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeAll("]}]") catch return error.OutOfMemory;
}

/// `wireQuestion`: the question in its Decisions type, fields in pi's order.
fn writeQuestion(a: Allocator, w: *Writer, id: []const u8, question: Question) Error!void {
    switch (question) {
        .choice => |choice| {
            writeHead(w, "choice", id) catch return error.OutOfMemory;
            w.writeAll(",\"instructions\":") catch return error.OutOfMemory;
            pi_args.writeJsonString(w, choice.instructions) catch return error.OutOfMemory;
            w.writeAll(",\"choices\":[") catch return error.OutOfMemory;
            for (choice.criteria, 0..) |criterion, i| {
                if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                w.writeAll("{\"value\":") catch return error.OutOfMemory;
                pi_args.writeJsonString(w, criterion.value) catch return error.OutOfMemory;
                if (criterion.description) |description| {
                    if (description.len != 0) {
                        w.writeAll(",\"description\":") catch return error.OutOfMemory;
                        pi_args.writeJsonString(w, description) catch return error.OutOfMemory;
                    }
                }
                w.writeByte('}') catch return error.OutOfMemory;
            }
            w.writeAll("]}") catch return error.OutOfMemory;
        },
        .score => |score| {
            writeHead(w, "score", id) catch return error.OutOfMemory;
            w.writeAll(",\"instructions\":") catch return error.OutOfMemory;
            pi_args.writeJsonString(w, score.instructions) catch return error.OutOfMemory;
            w.writeAll(",\"levels\":[") catch return error.OutOfMemory;
            for (score.levels, 0..) |level, i| {
                if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                w.writeAll("{\"label\":") catch return error.OutOfMemory;
                pi_args.writeJsonString(w, level) catch return error.OutOfMemory;
                w.writeByte('}') catch return error.OutOfMemory;
            }
            w.writeAll("]}") catch return error.OutOfMemory;
        },
        .bool => |yes_no| {
            writeHead(w, "predicate", id) catch return error.OutOfMemory;
            w.writeAll(",\"instructions\":") catch return error.OutOfMemory;
            pi_args.writeJsonString(w, try predicateInstructions(a, yes_no)) catch return error.OutOfMemory;
            w.writeByte('}') catch return error.OutOfMemory;
        },
    }
}

fn writeHead(w: *Writer, kind: []const u8, id: []const u8) Writer.Error!void {
    try w.writeAll("{\"type\":\"");
    try w.writeAll(kind);
    try w.writeAll("\",\"name\":");
    try pi_args.writeJsonString(w, id);
}

/// `predicateInstructions`: a predicate has no criteria field, so the meanings of
/// true and false are appended to the instructions.
fn predicateInstructions(a: Allocator, yes_no: @FieldType(Question, "bool")) Allocator.Error![]const u8 {
    var meanings: [2][]const u8 = undefined;
    var count: usize = 0;
    if (yes_no.true_meaning) |meaning| {
        if (meaning.len != 0) {
            meanings[count] = try std.fmt.allocPrint(a, "True means: {s}", .{meaning});
            count += 1;
        }
    }
    if (yes_no.false_meaning) |meaning| {
        if (meaning.len != 0) {
            meanings[count] = try std.fmt.allocPrint(a, "False means: {s}", .{meaning});
            count += 1;
        }
    }
    if (count == 0) return yes_no.instructions;
    const joined = try std.mem.join(a, "\n", meanings[0..count]);
    return std.mem.concat(a, u8, &.{ yes_no.instructions, "\n\n", joined });
}

// ── The reply ─────────────────────────────────────────────────────────

const unexpected = label ++ " returned an unexpected response";

/// pi's `classify` reply half: the usage first (a billed request keeps it even
/// when the answers cannot be read), then the answers in the context's order.
pub fn decode(a: Allocator, context: Context, body: Value, options: classifier.DecodeOptions) Allocator.Error!classifier.Output {
    if (!classifier.isRecord(body)) return classifier.failed(try a.dupe(u8, unexpected), options);
    const usage = classifier.parseUsage(body.object.get("usage") orelse Value{ .null = {} });
    const decoded = try parseAnswers(a, context, body.object.get("answers") orelse Value{ .null = {} });
    var out = classifier.Output{ .usage = usage };
    switch (decoded) {
        .answers => |answers| out.answers = answers,
        .message => |message| {
            out = classifier.failed(message, options);
            // A request with malformed or refused answers was still billed.
            out.usage = usage;
        },
    }
    return out;
}

/// `parseAnswers`: the answer list keyed by `name`, then every question of the
/// context answered in order.
fn parseAnswers(a: Allocator, context: Context, value: Value) Allocator.Error!classifier.AnswerResult {
    if (value != .array) return .{ .message = try a.dupe(u8, unexpected) };
    const answers = try a.alloc(classifier.NamedAnswer, context.questions.len);
    for (context.questions, 0..) |named, i| {
        const answer = byName(value.array.items, named.id) orelse
            return .{ .message = try refuse(a, "{s} did not return an answer for {s}", .{ label, named.id }) };
        switch (try parseAnswer(a, named.id, named.question, answer)) {
            .answer => |parsed| answers[i] = .{ .id = named.id, .answer = parsed },
            .message => |message| return .{ .message = message },
        }
    }
    return .{ .answers = answers };
}

/// pi's `byName`: the last answer whose `name` is the id.
fn byName(items: []const Value, id: []const u8) ?Value {
    var found: ?Value = null;
    for (items) |item| {
        if (!classifier.isRecord(item)) continue;
        const name = item.object.get("name") orelse continue;
        if (name != .string) continue;
        if (std.mem.eql(u8, name.string, id)) found = item;
    }
    return found;
}

const Parsed = union(enum) { answer: classifier.Answer, message: []const u8 };
const Number = union(enum) { number: f64, message: []const u8 };
const Probabilities = union(enum) { list: []const classifier.Probability, message: []const u8 };

fn parseAnswer(a: Allocator, id: []const u8, question: Question, answer: Value) Allocator.Error!Parsed {
    const kind = answer.object.get("type") orelse Value{ .null = {} };
    if (kind == .string and std.mem.eql(u8, kind.string, "refusal")) {
        return .{ .message = try refuse(a, "{s} refused to answer {s}", .{ label, id }) };
    }
    switch (question) {
        .choice => {
            const chosen = answer.object.get("choice") orelse Value{ .null = {} };
            if (kind != .string or !std.mem.eql(u8, kind.string, "choice") or chosen != .string) {
                return .{ .message = try refuse(a, "{s} did not return a choice answer for {s}", .{ label, id }) };
            }
            const probabilities = switch (try readProbabilities(a, id, answer.object.get("probabilities") orelse Value{ .null = {} })) {
                .list => |list| list,
                .message => |message| return .{ .message = message },
            };
            const confidence = switch (try readNumber(a, id, answer.object.get("confidence") orelse Value{ .null = {} }, "confidence")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            return .{ .answer = .{ .choice = .{ .choice = chosen.string, .probabilities = probabilities, .confidence = confidence } } };
        },
        .score => {
            if (kind != .string or !std.mem.eql(u8, kind.string, "score")) {
                return .{ .message = try refuse(a, "{s} did not return a score answer for {s}", .{ label, id }) };
            }
            const score = switch (try readNumber(a, id, answer.object.get("score") orelse Value{ .null = {} }, "score")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            const confidence = switch (try readNumber(a, id, answer.object.get("confidence") orelse Value{ .null = {} }, "confidence")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            return .{ .answer = .{ .score = .{ .score = score, .confidence = confidence } } };
        },
        .bool => {
            if (kind != .string or !std.mem.eql(u8, kind.string, "predicate")) {
                return .{ .message = try refuse(a, "{s} did not return a predicate answer for {s}", .{ label, id }) };
            }
            const probability = switch (try readNumber(a, id, answer.object.get("probability") orelse Value{ .null = {} }, "probability")) {
                .number => |value| value,
                .message => |message| return .{ .message = message },
            };
            return .{ .answer = .{ .bool = .{ .probability = probability } } };
        },
    }
}

/// `requiredNumber` for one answer field: `confidence for <id>` and friends.
fn readNumber(a: Allocator, id: []const u8, value: Value, what: []const u8) Allocator.Error!Number {
    const number = classifier.number(value) orelse
        return .{ .message = try classifier.invalidNumberText(a, label, try classifier.answerField(a, what, id)) };
    return .{ .number = number };
}

/// `choiceProbabilities`: a list of `{ value, probability }` records, every value
/// a string and every probability finite.
fn readProbabilities(a: Allocator, id: []const u8, value: Value) Allocator.Error!Probabilities {
    if (value != .array) return .{ .message = try refuse(a, "{s} returned invalid probabilities for {s}", .{ label, id }) };
    const list = try a.alloc(classifier.Probability, value.array.items.len);
    for (value.array.items, 0..) |entry, i| {
        if (!classifier.isRecord(entry)) return .{ .message = try refuse(a, "{s} returned invalid probabilities for {s}", .{ label, id }) };
        const named = entry.object.get("value") orelse Value{ .null = {} };
        if (named != .string) return .{ .message = try refuse(a, "{s} returned invalid probabilities for {s}", .{ label, id }) };
        const probability = classifier.number(entry.object.get("probability") orelse Value{ .null = {} }) orelse
            return .{ .message = try classifier.invalidNumberText(a, label, try classifier.probabilityField(a, id, named.string)) };
        list[i] = .{ .value = named.string, .probability = probability };
    }
    return .{ .list = list };
}

fn refuse(a: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, fmt, args);
}
