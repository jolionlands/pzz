//! Port of pi 1.4.0 `pi-ai/dist/api/azure-openai-config.js`.
//!
//! It resolves the three things an Azure request needs before it is written: the base
//! URL, the api version and the deployment name. Every function is pure over the values
//! it is given - the `AZURE_OPENAI_*` environment is read by the caller and passed in
//! `Env` - so a test's cases are the only source of a value.
//!
//! ## The api version
//!
//! pi defaults `DEFAULT_AZURE_API_VERSION` to `"v1"`, and normalizes an Azure host to
//! the `/openai/v1` surface, which is the OpenAI-compatible endpoint: the version lives
//! in the path, so a request carries no `api-version` query. pz writes that surface, and
//! it refuses a dated api version by name (`error.UnsupportedApiVersion`) instead of
//! sending a request to the wrong path: the legacy `/openai/deployments/<name>/...`
//! surface (which the Azure SDK builds for a dated version) is not modelled, and a wrong
//! URL is worse than a refusal.
const std = @import("std");
const jstext = @import("../jstext.zig");
const whatwg_url = @import("../whatwg_url.zig");

const Allocator = std.mem.Allocator;

/// pi `DEFAULT_AZURE_API_VERSION`.
pub const default_api_version = "v1";

/// The only api version pz writes: the `/openai/v1` surface.
pub const supported_api_version = default_api_version;

pub const Error = error{
    /// pi's refusal when neither an env value, a resource name nor `model.baseUrl` names
    /// an endpoint.
    MissingBaseUrl,
    /// `new URL(baseUrl)` refused the string (pi's "Invalid Azure OpenAI base URL").
    InvalidBaseUrl,
    /// A dated api version: see the module note.
    UnsupportedApiVersion,
} || Allocator.Error;

/// The `AZURE_OPENAI_*` values pi reads through `getProviderEnvValue(name, env)`.
///
/// pi reads the request's `env` override first and the process environment second; the
/// caller does the same and passes the result here.
pub const Env = struct {
    /// `AZURE_OPENAI_BASE_URL`.
    base_url: ?[]const u8 = null,
    /// `AZURE_OPENAI_RESOURCE_NAME`.
    resource_name: ?[]const u8 = null,
    /// `AZURE_OPENAI_API_VERSION`.
    api_version: ?[]const u8 = null,
    /// `AZURE_OPENAI_DEPLOYMENT_NAME_MAP`: `"<modelId>=<deployment>,<modelId>=<deployment>"`.
    deployment_map: ?[]const u8 = null,
};

/// pi's request options and model facts, as far as this module reads them.
pub const Options = struct {
    env: Env = .{},
    /// `options.azureBaseUrl`.
    base_url: ?[]const u8 = null,
    /// `options.azureResourceName`.
    resource_name: ?[]const u8 = null,
    /// `options.azureApiVersion`.
    api_version: ?[]const u8 = null,
    /// `options.azureDeploymentName`.
    deployment_name: ?[]const u8 = null,
    /// `model.baseUrl`.
    model_base_url: ?[]const u8 = null,
};

/// pi `resolveAzureConfig`: the normalized base URL and the api version.
pub const Config = struct {
    /// Owned by the allocator `resolveConfig` was given; a trailing slash is stripped and
    /// an Azure host carries the `/openai/v1` path.
    base_url: []const u8,
    /// `"v1"` or the caller's value, which must equal it.
    api_version: []const u8,

    pub fn deinit(self: Config, a: Allocator) void {
        a.free(self.base_url);
    }
};

/// JavaScript's `||` over optional strings: an empty value is falsy.
fn firstFilled(values: []const ?[]const u8) ?[]const u8 {
    for (values) |value| {
        const s = value orelse continue;
        if (s.len != 0) return s;
    }
    return null;
}

fn endsWith(text: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, text, suffix);
}

fn stripTrailingSlashes(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and text[end - 1] == '/') end -= 1;
    return text[0..end];
}

/// pi `parseDeploymentNameMap`: `"a=b,c=d"` to pairs; blank entries and entries without
/// both sides are skipped, and both sides are trimmed.
pub const DeploymentMap = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *DeploymentMap, a: Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            a.free(entry.key_ptr.*);
            a.free(entry.value_ptr.*);
        }
        self.map.deinit(a);
        self.* = undefined;
    }

    /// The deployment a model id maps to, or null.
    pub fn get(self: DeploymentMap, model_id: []const u8) ?[]const u8 {
        return self.map.get(model_id);
    }
};

/// pi `parseDeploymentNameMap(value)`.
pub fn parseDeploymentNameMap(a: Allocator, value: ?[]const u8) Allocator.Error!DeploymentMap {
    var out: DeploymentMap = .{};
    errdefer out.deinit(a);
    const raw = value orelse return out;
    var rest = raw;
    while (true) {
        const comma = std.mem.indexOfScalar(u8, rest, ',');
        const entry = if (comma) |i| rest[0..i] else rest;
        if (comma) |i| rest = rest[i + 1..];
        const trimmed = jstext.trim(entry);
        if (trimmed.len == 0) {
            if (comma == null) break;
            continue;
        }
        // `trimmed.split("=", 2)`: the second side is everything after the first `=`.
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
            const model_id = jstext.trim(trimmed[0..eq]);
            const separator = std.mem.indexOfScalarPos(u8, trimmed, eq + 1, '=') orelse trimmed.len;
            const deployment = jstext.trim(trimmed[eq + 1 .. separator]);
            if (model_id.len != 0 and deployment.len != 0) {
                const value_copy = try a.dupe(u8, deployment);
                errdefer a.free(value_copy);
                // `Map.set` replaces the value of an existing key and keeps the key.
                if (out.map.getPtr(model_id)) |slot| {
                    a.free(slot.*);
                    slot.* = value_copy;
                } else {
                    const key_copy = try a.dupe(u8, model_id);
                    errdefer a.free(key_copy);
                    try out.map.put(a, key_copy, value_copy);
                }
            }
        }
        if (comma == null) break;
    }
    return out;
}

/// pi `resolveDeploymentName`: the explicit name, then the model id's map entry, then the
/// model id itself. The result is owned.
pub fn resolveDeploymentName(a: Allocator, model_id: []const u8, options: Options) Allocator.Error![]u8 {
    // `options.azureDeploymentName` is used as it is, not trimmed.
    if (firstFilled(&.{options.deployment_name})) |name| return a.dupe(u8, name);
    if (firstFilled(&.{options.env.deployment_map})) |raw| {
        var map = try parseDeploymentNameMap(a, raw);
        defer map.deinit(a);
        if (map.get(model_id)) |mapped| return a.dupe(u8, mapped);
    }
    return a.dupe(u8, model_id);
}

/// pi `isAzureHost`: the three host suffixes Azure serves.
fn isAzureHost(hostname: []const u8) bool {
    return endsWith(hostname, ".openai.azure.com") or
        endsWith(hostname, ".cognitiveservices.azure.com") or
        endsWith(hostname, ".ai.azure.com");
}

/// pi `normalizeAzureBaseUrl`: an Azure host is put on its `/openai/v1` surface, the
/// query is dropped there, and a trailing slash is never kept.
pub fn normalizeBaseUrl(a: Allocator, base_url: []const u8) Error![]u8 {
    const trimmed = stripTrailingSlashes(jstext.trim(base_url));
    // The URL parser allocates every part it returns; a private arena keeps the caller's
    // allocator holding only the result.
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const ar = scratch.allocator();
    var url = whatwg_url.parse(ar, trimmed) catch return error.InvalidBaseUrl;

    var path_buf: std.Io.Writer.Allocating = .init(ar);
    url.writePathname(&path_buf.writer) catch return error.OutOfMemory;
    const pathname = stripTrailingSlashes(path_buf.written());

    if (isAzureHost(url.hostname()) and
        (pathname.len == 0 or std.mem.eql(u8, pathname, "/") or
            std.mem.eql(u8, pathname, "/openai") or std.mem.eql(u8, pathname, "/openai/v1/responses")))
    {
        url.path = .{ .list = &.{ "openai", "v1" } };
        url.query = null;
    }
    const href = url.hrefAlloc(ar) catch return error.OutOfMemory;
    return a.dupe(u8, stripTrailingSlashes(href));
}

/// pi `resolveAzureBaseUrl`.
pub fn resolveBaseUrl(a: Allocator, options: Options) Error![]u8 {
    // `options?.azureBaseUrl?.trim()`: a value that trims to nothing is falsy.
    const option_base: ?[]const u8 = if (options.base_url) |raw| blk: {
        const trimmed = jstext.trim(raw);
        break :blk if (trimmed.len == 0) null else trimmed;
    } else null;
    const env_base: ?[]const u8 = if (options.env.base_url) |raw| blk: {
        const trimmed = jstext.trim(raw);
        break :blk if (trimmed.len == 0) null else trimmed;
    } else null;
    const resource_name = firstFilled(&.{ options.resource_name, options.env.resource_name });

    var resolved: ?[]const u8 = firstFilled(&.{ option_base, env_base });
    var built: ?[]u8 = null;
    defer if (built) |b| a.free(b);
    if (resolved == null) {
        if (resource_name) |name| {
            // pi `buildDefaultBaseUrl(resourceName)`.
            built = try std.fmt.allocPrint(a, "https://{s}.openai.azure.com/openai/v1", .{name});
            resolved = built;
        }
    }
    if (resolved == null) resolved = firstFilled(&.{options.model_base_url});
    const base = resolved orelse return error.MissingBaseUrl;
    return normalizeBaseUrl(a, base);
}

/// pi `resolveAzureConfig`.
pub fn resolveConfig(a: Allocator, options: Options) Error!Config {
    const api_version = firstFilled(&.{ options.api_version, options.env.api_version }) orelse default_api_version;
    if (!std.mem.eql(u8, api_version, supported_api_version)) return error.UnsupportedApiVersion;
    const base_url = try resolveBaseUrl(a, options);
    return .{ .base_url = base_url, .api_version = api_version };
}
