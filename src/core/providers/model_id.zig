//! The model a provider is called with.
//!
//! pz names a model `provider/id` when it selects one: that is the spelling
//! the picker shows, the session keeps and the cycle steps through. A provider
//! is called with the id alone, the way pi calls it, so the wrapper in this
//! file answers with the registry's own id for the model the session names.
const std = @import("std");
const api = @import("api.zig");
const models_json = @import("models_json.zig");

/// The id a provider is called with: the registry's own id for the model the
/// session names. A model the registry does not know is passed through
/// unchanged, so a name pz cannot resolve is the provider's to refuse.
pub fn modelId(entries: []const models_json.ModelEntry, model: []const u8) []const u8 {
    return target(entries, null, model).id;
}

/// The provider and the id a request is sent with.
pub const Target = struct {
    provider: ?[]const u8,
    id: []const u8,
};

/// The provider and id a request for `model` on `provider` is sent with.
///
/// A provider that has the model under that exact id is called with it. A
/// model the registry knows by its `provider/id` reference goes to that
/// entry's provider with the entry's id: the reference names the provider,
/// whatever provider the run had before the pick. Calling the run's provider
/// with the id alone sent a hub lane picked on an `ollama-cloud` run on as
/// `ollama-cloud` + `host/lane`, and the route took `host/` for a provider.
/// A built-in entry names no provider and keeps the request's. A name the
/// registry does not know passes through unchanged.
pub fn target(entries: []const models_json.ModelEntry, provider: ?[]const u8, model: []const u8) Target {
    const entry = models_json.refEntry(entries, provider, model) orelse return .{ .provider = provider, .id = model };
    return .{ .provider = entry.provider orelse provider, .id = entry.id };
}

/// A provider that is called with the model id.
///
/// The wrapper owns nothing: the provider it wraps is owned by the runtime and
/// is released there, so the wrapper is a plain value that lives as long as the
/// run it serves.
pub const IdProvider = struct {
    provider: api.Provider,
    inner: *api.Provider,
    entries: []const models_json.ModelEntry,

    pub fn init(inner: *api.Provider, entries: []const models_json.ModelEntry) IdProvider {
        return .{ .provider = .{ .vt = &vt }, .inner = inner, .entries = entries };
    }

    const vt = api.Provider.Vt{ .start = startFn, .endpoint = endpointFn };

    fn startFn(p: *api.Provider, req: api.Request) anyerror!*api.Stream {
        const self: *IdProvider = @fieldParentPtr("provider", p);
        var out = req;
        const to = target(self.entries, req.provider, req.model);
        out.model = to.id;
        // Only a request that names its provider has it corrected. One that
        // names none (a compaction) is the route's current provider, and a
        // bare id that reads as another provider's reference must not move
        // it to that provider's endpoint and credential.
        if (req.provider != null) out.provider = to.provider;
        return self.inner.start(out);
    }

    /// The endpoint belongs to the provider that posts the request, so the
    /// wrapper forwards the question instead of answering it.
    fn endpointFn(p: *api.Provider, buf: []u8) ?[]const u8 {
        const self: *IdProvider = @fieldParentPtr("provider", p);
        return self.inner.endpointName(buf);
    }
};

// --- Tests ---

/// A provider that records the model it was called with and answers with an
/// empty stream.
const Recorder = struct {
    provider: api.Provider,
    seen: []const u8 = "",
    seen_provider: ?[]const u8 = null,
    stream: RecorderStream = .{},

    const vt = api.Provider.Vt{ .start = startFn };

    fn startFn(p: *api.Provider, req: api.Request) anyerror!*api.Stream {
        const self: *Recorder = @fieldParentPtr("provider", p);
        self.seen = req.model;
        self.seen_provider = req.provider;
        return &self.stream.stream;
    }
};

// The owner's resumed session kept `ollama-cloud` beside a hub lane picked
// as `hub/host/lane`. The wrapper sent `ollama-cloud` + `host/lane`, the
// route read `host/` as the provider `host` (a direct server the profile
// also names), and that server answered 404: "The model host/lane does not
// exist".
test "a model reference goes to the provider it names, unless the request's provider serves that id" {
    const entries = [_]models_json.ModelEntry{
        .{ .provider = "hub", .id = "host/lane", .name = "lane", .ref = "hub/host/lane" },
        .{ .provider = "host", .id = "served-name", .name = "direct", .ref = "host/served-name" },
        .{ .provider = "router", .id = "lab/big", .name = "routed", .ref = "router/lab/big" },
        .{ .provider = "lab", .id = "big", .name = "big", .ref = "lab/big" },
        .{ .provider = null, .id = "claude-sonnet-4-5", .name = "claude-sonnet-4-5", .ref = "claude-sonnet-4-5" },
    };
    var recorder = Recorder{ .provider = .{ .vt = &Recorder.vt } };
    var wrapped = IdProvider.init(&recorder.provider, &entries);
    const Case = struct { provider: ?[]const u8, model: []const u8 };
    const cases = [_]Case{
        .{ .provider = "ollama-cloud", .model = "hub/host/lane" },
        .{ .provider = "hub", .model = "hub/host/lane" },
        .{ .provider = "hub", .model = "host/lane" },
        .{ .provider = "router", .model = "lab/big" },
        .{ .provider = "ollama-cloud", .model = "lab/big" },
        .{ .provider = "anthropic", .model = "claude-sonnet-4-5" },
        .{ .provider = null, .model = "hub/host/lane" },
    };
    var buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    for (cases) |case| {
        const stream = try wrapped.provider.start(.{ .provider = case.provider, .model = case.model, .msgs = &.{} });
        stream.deinit();
        try out.print("{s} {s} -> {s} {s}\n", .{ case.provider orelse "-", case.model, recorder.seen_provider orelse "-", recorder.seen });
    }
    try std.testing.expectEqualStrings(
        \\ollama-cloud hub/host/lane -> hub host/lane
        \\hub hub/host/lane -> hub host/lane
        \\hub host/lane -> hub host/lane
        \\router lab/big -> router lab/big
        \\ollama-cloud lab/big -> lab big
        \\anthropic claude-sonnet-4-5 -> anthropic claude-sonnet-4-5
        \\- hub/host/lane -> - host/lane
        \\
    , out.buffered());
}

const RecorderStream = struct {
    const vt = api.Stream.Vt{ .next = next, .deinit = deinit };

    stream: api.Stream = .{ .vt = &vt },

    fn next(_: *api.Stream) anyerror!?api.Event {
        return null;
    }

    fn deinit(_: *api.Stream) void {}
};

test "a provider is called with the model id, not the provider-qualified name" {
    const entries = [_]models_json.ModelEntry{
        .{ .provider = "hub", .id = "deepseek-v4-flash", .name = "DeepSeek", .ref = "hub/deepseek-v4-flash" },
    };
    var recorder = Recorder{ .provider = .{ .vt = &Recorder.vt } };
    var wrapped = IdProvider.init(&recorder.provider, &entries);

    const stream = try wrapped.provider.start(.{ .model = "hub/deepseek-v4-flash", .msgs = &.{} });
    defer stream.deinit();

    try std.testing.expectEqualStrings("deepseek-v4-flash", recorder.seen);
}

test "a built-in bare id is the id the provider is called with" {
    const entries = [_]models_json.ModelEntry{
        .{ .provider = null, .id = "claude-sonnet-4-5", .name = "claude-sonnet-4-5", .ref = "claude-sonnet-4-5" },
    };
    var recorder = Recorder{ .provider = .{ .vt = &Recorder.vt } };
    var wrapped = IdProvider.init(&recorder.provider, &entries);

    const stream = try wrapped.provider.start(.{ .model = "claude-sonnet-4-5", .msgs = &.{} });
    defer stream.deinit();

    try std.testing.expectEqualStrings("claude-sonnet-4-5", recorder.seen);
}

test "a model the registry does not know is passed through unchanged" {
    const entries = [_]models_json.ModelEntry{
        .{ .provider = "hub", .id = "deepseek-v4-flash", .name = "DeepSeek", .ref = "hub/deepseek-v4-flash" },
    };
    var recorder = Recorder{ .provider = .{ .vt = &Recorder.vt } };
    var wrapped = IdProvider.init(&recorder.provider, &entries);

    const stream = try wrapped.provider.start(.{ .model = "some-model-pz-does-not-know", .msgs = &.{} });
    defer stream.deinit();

    try std.testing.expectEqualStrings("some-model-pz-does-not-know", recorder.seen);
}
