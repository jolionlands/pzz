//! The model a Pi-profile run uses, and the names it refuses.
//!
//! Pi resolves `--model` against the catalog of the agent directory: the
//! models.json of the profile plus its own bundled catalog. A name that names
//! nothing is refused with pi's wording (`Error: Model "x" not found. Use
//! --list-models to see available models.`), not with a dialect error from
//! whichever provider happened to be selected.
//!
//! pz's Pi-profile mode calls the models the profile's file names, so that
//! file is the catalog here. With no `--model` and no default in the profile,
//! pi uses the first available model; pz does the same, so a profile with one
//! provider works without naming the model.

const std = @import("std");
const models_json = @import("../core/providers/models_json.zig");

/// The model a run uses.
pub const Model = struct {
    provider: []const u8,
    id: []const u8,
};

/// What the choice turned out to be.
pub const Choice = union(enum) {
    /// The model the run uses.
    model: Model,
    /// The name matched no model of the catalog.
    unknown,
    /// The catalog names no model at all.
    empty,
};

/// The model a run uses, given the registry of the profile.
///
/// `requested` is the `--model` text, or null when the command line named
/// none. `provider` is the `--provider` name, which restricts the search to
/// one provider, the way pi restricts `--model`.
///
/// The rules are pi's (`core/model-resolver.js`): an exact `provider/id`,
/// then an exact id, then a case-insensitive substring of the id. A name that
/// matches nothing is `unknown`, and the caller refuses it with pi's
/// message.
pub fn choose(reg: *const models_json.Registry, requested: ?[]const u8, provider: ?[]const u8) Choice {
    const cfg = reg.config orelse return .empty;
    if (requested) |text| {
        if (text.len == 0) return .empty;
        return resolveNamed(cfg, reg, text, provider);
    }
    // No name: pi uses the first available model, and a model pz can speak
    // comes first.
    for (cfg.providers) |p| {
        if (provider) |want| {
            if (!std.ascii.eqlIgnoreCase(want, p.name)) continue;
        }
        for (p.models) |m| {
            if (callable(p, m)) return .{ .model = .{ .provider = p.name, .id = m.id } };
        }
    }
    for (cfg.providers) |p| {
        if (provider) |want| {
            if (!std.ascii.eqlIgnoreCase(want, p.name)) continue;
        }
        for (p.models) |m| {
            return .{ .model = .{ .provider = p.name, .id = m.id } };
        }
    }
    return .empty;
}

/// True when pz can call the model in Pi-profile mode: the dialect has to be
/// one of pi's chat dialects with a port of pi-ai's request writer
/// (`models_json.zig`: `Api.streamsPiChat`, the gate `Api.requirePi` uses), so
/// the picker follows that registry instead of repeating the list. A
/// classifier dialect is not callable for chat even though its writer landed.
fn callable(p: models_json.Provider, m: models_json.Model) bool {
    const api = m.api orelse p.api orelse return false;
    return api.streamsPiChat();
}

/// The model a `--model` text names.
///
/// The text is split the way pi splits it: an optional `provider/` prefix and
/// an optional `:thinking` suffix. A glob is left to the caller: the model
/// registry resolves it against the provider's rows.
fn resolveNamed(cfg: models_json.Config, reg: *const models_json.Registry, text: []const u8, provider: ?[]const u8) Choice {
    const spec = models_json.parseModelSpec(text);
    // Pi 1.4.0 `core/model-resolver.js` `selectReference` reads the whole text
    // as a model id first, and its `splitProviderPrefix` answers a provider
    // only when the pool really has one by that name:
    //
    //   const raw = pool.filter((model) => model.id.toLowerCase() === lowerText);
    //   const split = splitProviderPrefix(text, pool);
    //   const provider = models.find((model) => model.provider.toLowerCase() === prefix)?.provider;
    //   return provider ? { provider, modelText } : undefined;
    //
    // A gateway id such as the hub's `deepseek/deepseek-v4.1-flash` is
    // therefore ONE id on `hub` - not the model `deepseek-v4.1-flash` of a
    // provider `deepseek`, which the hub serves as a different route. Splitting
    // it first sent the request to the wrong route.
    const split_provider: ?[]const u8 = if (spec.provider) |prefix| blk: {
        for (cfg.providers) |p| {
            if (provider) |want| {
                if (!std.ascii.eqlIgnoreCase(want, p.name)) continue;
            }
            if (std.ascii.eqlIgnoreCase(prefix, p.name)) break :blk p.name;
        }
        break :blk null;
    } else null;
    // `named` of `selectReference`: the named provider's own literal id beats
    // its fuzzy matches, and the whole text under that same provider is next.
    if (split_provider) |want| {
        if (namedModel(cfg, want, spec.id)) |m| return .{ .model = m };
        if (namedModel(cfg, want, text)) |m| return .{ .model = m };
    }
    // `raw`: the whole text is the id of one of the catalog's models.
    if (namedModel(cfg, provider, text)) |m| return .{ .model = m };
    const want_provider = spec.provider orelse provider;
    // A glob names a set of models, not one: the registry resolves it.
    if (std.mem.indexOfAny(u8, spec.id, "*?") != null) {
        if (matchesGlob(cfg, want_provider, spec.id)) return .{ .model = .{ .provider = want_provider orelse "", .id = spec.id } };
        return .unknown;
    }
    // An exact `provider/id`.
    if (want_provider) |want| {
        for (cfg.providers) |p| {
            if (!std.ascii.eqlIgnoreCase(want, p.name)) continue;
            for (p.models) |m| {
                if (std.mem.eql(u8, m.id, spec.id)) return .{ .model = .{ .provider = p.name, .id = m.id } };
            }
        }
    } else {
        // An exact id, in the order the file names the providers.
        for (cfg.providers) |p| {
            for (p.models) |m| {
                if (std.mem.eql(u8, m.id, spec.id)) return .{ .model = .{ .provider = p.name, .id = m.id } };
            }
        }
    }
    // A fuzzy match: the id of a model contains the text, the way pi's
    // `fuzzyMatches` reads it.
    if (bestFuzzy(cfg, want_provider, spec.id)) |m| {
        return .{ .model = m };
    }
    // A model pz's own registry knows but the profile does not name is not a
    // name that names nothing: the caller reports what is wrong with it (the
    // dialect, the key), not that it does not exist.
    if (knownToRegistry(reg, want_provider, spec.id)) {
        return .{ .model = .{ .provider = want_provider orelse "", .id = spec.id } };
    }
    return .unknown;
}

/// Pi's `selectReference` literal lookup: a model whose id is the text,
/// optionally only under one provider. Pi compares both lowercased.
fn namedModel(cfg: models_json.Config, provider: ?[]const u8, id: []const u8) ?Model {
    for (cfg.providers) |p| {
        if (provider) |want| {
            if (!std.ascii.eqlIgnoreCase(want, p.name)) continue;
        }
        for (p.models) |m| {
            if (std.ascii.eqlIgnoreCase(m.id, id)) return .{ .provider = p.name, .id = m.id };
        }
    }
    return null;
}

/// True when a glob matches at least one model of the catalog.
fn matchesGlob(cfg: models_json.Config, provider: ?[]const u8, glob: []const u8) bool {
    for (cfg.providers) |p| {
        if (provider) |want| {
            if (!std.ascii.eqlIgnoreCase(want, p.name)) continue;
        }
        for (p.models) |m| {
            if (globMatch(glob, m.id)) return true;
        }
    }
    return false;
}

/// The best fuzzy match for a text, the way pi picks one: an alias (an id
/// without a dated suffix) wins, then the greatest id.
fn bestFuzzy(cfg: models_json.Config, provider: ?[]const u8, text: []const u8) ?Model {
    var best: ?models_json.Model = null;
    for (cfg.providers) |p| {
        if (provider) |want| {
            if (!std.ascii.eqlIgnoreCase(want, p.name)) continue;
        }
        for (p.models) |m| {
            if (!containsIgnoreCase(m.id, text)) continue;
            const current = best orelse {
                best = m;
                continue;
            };
            if (prefer(m.id, current.id)) best = m;
        }
    }
    if (best) |m| return .{ .provider = providerName(cfg, m, provider), .id = m.id };
    return null;
}

/// The provider a model belongs to: the one the file named it under.
fn providerName(cfg: models_json.Config, m: models_json.Model, provider: ?[]const u8) []const u8 {
    if (provider) |want| return want;
    for (cfg.providers) |p| {
        for (p.models) |other| {
            if (std.mem.eql(u8, other.id, m.id)) return p.name;
        }
    }
    return "";
}

/// True when `candidate` is the better fuzzy match than `current`: an alias
/// beats a dated id, and then the greater id wins.
fn prefer(candidate: []const u8, current: []const u8) bool {
    const candidate_alias = isAlias(candidate);
    const current_alias = isAlias(current);
    if (candidate_alias != current_alias) return candidate_alias;
    return std.mem.order(u8, candidate, current) == .gt;
}

/// True when an id is an alias: pi reads an id with a dated suffix as a
/// dated version, and every other id as an alias.
fn isAlias(id: []const u8) bool {
    if (std.mem.endsWith(u8, id, "-latest")) return true;
    if (id.len < 9) return true;
    const tail = id[id.len - 9 ..];
    if (tail[0] != '-') return true;
    for (tail[1..]) |c| {
        if (c < '0' or c > '9') return true;
    }
    return false;
}

/// True when pz's registry knows the model: a model of the file, or a model
/// of the built-in catalog.
fn knownToRegistry(reg: *const models_json.Registry, provider: ?[]const u8, id: []const u8) bool {
    if (provider) |want| {
        for (reg.models) |row| {
            const name = row.provider orelse continue;
            if (!std.ascii.eqlIgnoreCase(want, name)) continue;
            if (std.mem.eql(u8, row.id, id)) return true;
        }
        return false;
    }
    for (reg.models) |row| {
        if (std.mem.eql(u8, row.id, id)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// `*` matches any run of bytes, `?` exactly one; comparisons fold ASCII
/// case. The same rule pz's model patterns use.
fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: usize = 0;
    var star_t: usize = 0;
    var have_star = false;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            have_star = true;
            star_p = p;
            star_t = t;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t]))) {
            p += 1;
            t += 1;
        } else if (have_star) {
            p = star_p + 1;
            star_t += 1;
            t = star_t;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

fn registryOf(alloc: std.mem.Allocator, json: []const u8) !models_json.Registry {
    const cfg = try models_json.parse(alloc, json);
    return models_json.buildRegistry(alloc, .{ .providers = &.{}, .models = &.{} }, cfg, null);
}

const one_provider =
    \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"k",
    \\"models":[{"id":"stub-chat","name":"Stub Chat"},{"id":"stub-401","name":"Stub 401"}]}}}
;

test "a Pi profile with no --model uses the first model of its file, the way pi uses the first available one" {
    const a = testing.allocator;
    var reg = try registryOf(a, one_provider);
    defer reg.deinit();
    const choice = choose(&reg, null, null);
    try testing.expectEqualStrings("stub", choice.model.provider);
    try testing.expectEqualStrings("stub-chat", choice.model.id);
}

test "a Pi profile with no --model skips a model pz cannot speak" {
    const a = testing.allocator;
    // The dialect of the skipped model is one the chat gate refuses: every
    // registry row has a writer now, and the gate refuses the classifier
    // dialects, which pi does not stream. It is read from the registry rather
    // than named here: a name written into this fixture went stale every time
    // a writer landed (`anthropic-messages`, then `mistral-conversations`),
    // and this predicate does not (`openai-decisions` stays a classifier).
    const unstreamable = firstUnstreamableDialect() orelse return error.TestUnexpectedResult;
    const json = try std.fmt.allocPrint(a,
        \\{{"providers":{{"other":{{"baseUrl":"http://127.0.0.1:1/v1","api":"{s}",
        \\"models":[{{"id":"other-one"}}]}},"stub":{{"baseUrl":"http://127.0.0.1:2/v1","api":"openai-completions",
        \\"models":[{{"id":"stub-chat"}}]}}}}}}
    , .{unstreamable});
    defer a.free(json);
    var reg = try registryOf(a, json);
    defer reg.deinit();
    const choice = choose(&reg, null, null);
    try testing.expectEqualStrings("stub", choice.model.provider);
    try testing.expectEqualStrings("stub-chat", choice.model.id);
}

test "a --model name that matches nothing is unknown, not a dialect error" {
    const a = testing.allocator;
    var reg = try registryOf(a, one_provider);
    defer reg.deinit();
    try testing.expect(choose(&reg, "nosuchmodel", null) == .unknown);
    try testing.expect(choose(&reg, "stub/nosuchmodel", null) == .unknown);
}

/// The id of a dialect pz cannot speak for chat: a row of the gate that pi
/// does not stream. The table is the list, so this follows the gate the way
/// `callable` does instead of naming a dialect that may be opened next.
fn firstUnstreamableDialect() ?[]const u8 {
    for (models_json.dialects) |dialect| {
        if (!dialect.api.streamsPiChat()) return dialect.id;
    }
    return null;
}

test "a --model name that matches a model of the file is resolved" {
    const a = testing.allocator;
    var reg = try registryOf(a, one_provider);
    defer reg.deinit();
    const exact = choose(&reg, "stub/stub-chat", null);
    try testing.expectEqualStrings("stub", exact.model.provider);
    try testing.expectEqualStrings("stub-chat", exact.model.id);
    const bare = choose(&reg, "stub-401", null);
    try testing.expectEqualStrings("stub", bare.model.provider);
    try testing.expectEqualStrings("stub-401", bare.model.id);
    // A thinking suffix is not part of the name.
    const suffixed = choose(&reg, "stub/stub-chat:high", null);
    try testing.expectEqualStrings("stub-chat", suffixed.model.id);
}

test "a --model name is matched fuzzily, the way pi matches it" {
    const a = testing.allocator;
    var reg = try registryOf(a, one_provider);
    defer reg.deinit();
    const fuzzy = choose(&reg, "stub-chat", null);
    try testing.expectEqualStrings("stub-chat", fuzzy.model.id);
}

test "a profile without a models.json names no model" {
    const a = testing.allocator;
    var reg = try models_json.buildRegistry(a, .{ .providers = &.{}, .models = &.{} }, null, null);
    defer reg.deinit();
    try testing.expect(choose(&reg, null, null) == .empty);
    try testing.expect(choose(&reg, "anything", null) == .empty);
}

test "a --provider restricts the search to one provider" {
    const a = testing.allocator;
    var reg = try registryOf(a,
        \\{"providers":{"one":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","models":[{"id":"shared"}]},
        \\"two":{"baseUrl":"http://127.0.0.1:2/v1","api":"openai-completions","models":[{"id":"shared"}]}}}
    );
    defer reg.deinit();
    const named = choose(&reg, "shared", "two");
    try testing.expectEqualStrings("two", named.model.provider);
    const chosen = choose(&reg, null, "two");
    try testing.expectEqualStrings("two", chosen.model.provider);
}

test "a --model id that contains a slash is one id, not a provider and an id" {
    const a = testing.allocator;
    // The hub serves two routes that differ only in the id's first segment:
    // `deepseek-v4.1-flash` and `deepseek/deepseek-v4.1-flash`. Pi 1.4.0
    // `core/model-resolver.js` reads the whole text as an id first
    // (`selectReference`: `raw = pool.filter((model) => model.id.toLowerCase()
    // === lowerText)`) and only treats `provider/rest` as a provider when the
    // pool has a provider by that name (`splitProviderPrefix`). `deepseek` is
    // not a provider of this catalog, so the whole text names the `hub` row.
    var reg = try registryOf(a,
        \\{"providers":{"hub":{"baseUrl":"http://127.0.0.1:8280/v1","api":"openai-completions",
        \\"models":[{"id":"deepseek-v4.1-flash"},{"id":"deepseek/deepseek-v4.1-flash"}]}}}
    );
    defer reg.deinit();

    const bare = choose(&reg, "deepseek/deepseek-v4.1-flash", null);
    try testing.expectEqualStrings("hub", bare.model.provider);
    try testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", bare.model.id);

    // The qualified spelling names the same row: the first segment really is
    // the provider here.
    const qualified = choose(&reg, "hub/deepseek/deepseek-v4.1-flash", null);
    try testing.expectEqualStrings("hub", qualified.model.provider);
    try testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", qualified.model.id);

    // The plain id keeps its own row: the two routes stay apart.
    const plain = choose(&reg, "deepseek-v4.1-flash", null);
    try testing.expectEqualStrings("deepseek-v4.1-flash", plain.model.id);
}
