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
    for (entries) |e| {
        if (std.mem.eql(u8, e.ref, model)) return e.id;
    }
    return model;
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
        out.model = modelId(self.entries, req.model);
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
    stream: RecorderStream = .{},

    const vt = api.Provider.Vt{ .start = startFn };

    fn startFn(p: *api.Provider, req: api.Request) anyerror!*api.Stream {
        const self: *Recorder = @fieldParentPtr("provider", p);
        self.seen = req.model;
        return &self.stream.stream;
    }
};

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
