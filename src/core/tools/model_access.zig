//! The run's model registry and credential resolver, exposed to native tools.
//! Catalog metadata is borrowed for Access's lifetime. Auth results are owned
//! by the caller's arena; credentials never become process environment values.
const std = @import("std");
const providers = @import("../providers.zig");
pub const Header = @import("plugin.zig").Http.Header;

pub const ModelRef = struct { provider: []const u8, id: []const u8 };

pub const ModelInfo = struct {
    provider: []const u8,
    id: []const u8,
    api: []const u8,
    base_url: ?[]const u8 = null,
    headers: []const Header = &.{},
    /// Empty/zero mean the native catalog has no known metadata.
    input: []const []const u8 = &.{},
    context_window: u32 = 0,
    /// Native supported level names from pi_wire; empty means unknown.
    thinking_levels: []const []const u8 = &.{},
};

pub const Auth = struct {
    ok: bool,
    api_key: ?[]const u8 = null,
    headers: []const Header = &.{},
    base_url: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
};

/// Inputs are borrowed only for the synchronous call. A completion uses an
/// independent provider stream and never changes the run's current model.
pub const CompletionRequest = struct {
    model: ModelInfo,
    msgs: []const providers.Msg,
    opts: providers.Opts = .{},
    /// Applied after resolved model/auth headers, with same-name overrides.
    headers: []const Header = &.{},
    cancel: ?*providers.CancelPoll = null,
    /// This slot must be dedicated to this completion, never the main turn.
    abort_slot: ?*providers.AbortSlot = null,
    timeout_ms: ?u64 = null,
};

/// Canonical assistant content order is observable. Consumers may preserve
/// non-text positions as blank lines or filter them according to their source.
pub const CompletionPart = union(enum) {
    text: []const u8,
    other: void,
};

/// All text strings and the content array belong to the caller allocator and
/// survive provider/stream teardown. Preserve every canonical content position.
/// Presentation deltas cannot override a canonical final assistant. Explicit
/// cancellation and expired deadlines use .canceled; missing stop is an error.
pub const CompletionResult = struct {
    content: []const CompletionPart = &.{},
    stop_reason: providers.StopReason,
    usage: ?providers.Usage = null,
    error_text: ?[]const u8 = null,

    pub fn deinit(self: CompletionResult, alloc: std.mem.Allocator) void {
        for (self.content) |part| switch (part) {
            .text => |text| alloc.free(text),
            .other => {},
        };
        alloc.free(self.content);
        if (self.error_text) |message| alloc.free(message);
    }
};

pub const Access = struct {
    models: []const ModelInfo = &.{},
    context: ?*anyopaque = null,
    current_fn: *const fn (?*anyopaque) ?ModelInfo = noCurrent,
    /// Owned array in native availability order; metadata remains borrowed.
    available_fn: *const fn (?*anyopaque, std.mem.Allocator) anyerror![]const ModelInfo = noAvailable,
    session_id_fn: *const fn (?*anyopaque) ?[]const u8 = noSessionId,
    /// Empty is unrestricted; these are actual run scope refs, never inferred.
    scoped_models_fn: *const fn (?*anyopaque) []const ModelRef = noScopedModels,
    auth_fn: *const fn (?*anyopaque, std.mem.Allocator, ModelInfo) anyerror!Auth = noAuth,

    complete_fn: *const fn (?*anyopaque, std.mem.Allocator, CompletionRequest) anyerror!CompletionResult = noComplete,

    pub fn complete(self: *const Access, alloc: std.mem.Allocator, request: CompletionRequest) !CompletionResult {
        return self.complete_fn(self.context, alloc, request);
    }

    /// Caller frees the array. Its model metadata is borrowed from Access.
    pub fn getAvailable(self: *const Access, alloc: std.mem.Allocator) ![]const ModelInfo {
        return self.available_fn(self.context, alloc);
    }

    pub fn sessionId(self: *const Access) ?[]const u8 {
        return self.session_id_fn(self.context);
    }

    pub fn scopedModels(self: *const Access) []const ModelRef {
        return self.scoped_models_fn(self.context);
    }

    pub fn getAll(self: *const Access) []const ModelInfo {
        return self.models;
    }

    pub fn find(self: *const Access, provider: []const u8, id: []const u8) ?ModelInfo {
        for (self.models) |model| {
            if (std.mem.eql(u8, provider, model.provider) and std.mem.eql(u8, id, model.id)) return model;
        }
        return null;
    }

    pub fn current(self: *const Access) ?ModelInfo {
        return self.current_fn(self.context);
    }

    pub fn getApiKeyAndHeaders(self: *const Access, arena: std.mem.Allocator, model: ModelInfo) !Auth {
        return self.auth_fn(self.context, arena, model);
    }

    fn noComplete(_: ?*anyopaque, _: std.mem.Allocator, _: CompletionRequest) !CompletionResult {
        return error.ModelCompletionUnavailable;
    }

    fn noAvailable(_: ?*anyopaque, _: std.mem.Allocator) ![]const ModelInfo {
        return &.{};
    }

    fn noSessionId(_: ?*anyopaque) ?[]const u8 {
        return null;
    }

    fn noScopedModels(_: ?*anyopaque) []const ModelRef {
        return &.{};
    }

    fn noCurrent(_: ?*anyopaque) ?ModelInfo {
        return null;
    }

    fn noAuth(_: ?*anyopaque, _: std.mem.Allocator, _: ModelInfo) !Auth {
        return .{ .ok = false, .error_text = "Model authentication is unavailable" };
    }
};
