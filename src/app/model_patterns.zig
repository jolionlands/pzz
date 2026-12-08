//! Pure model pattern matching for `--models` patterns and `--list-models` search.
//!
//! No I/O, no globals, no ambient state: every function takes its inputs and
//! returns borrowed or caller-owned slices. Patterns borrow from the string
//! passed to `Pattern.parse`, so the caller keeps that string alive.
//!
//! Supported pattern forms (all case-insensitive):
//!   - `sonnet`                     fuzzy substring fallback over id, then provider
//!   - `claude-*` / `claude-?onnet` glob with `*` and `?`
//!   - `anthropic/claude-*`         provider-qualified
//!   - `*/claude-*`                 provider qualifier may itself be a glob
//!   - `anthropic/claude-4:high`    trailing `:thinking` suffix is stripped first
//!
//! A `:suffix` is only stripped when it names a known thinking level, so ids
//! that legitimately contain a colon (`ollama/llama3:8b`) survive intact.

const std = @import("std");

/// Thinking level carried by a `:suffix` on a pattern. Mirrors the CLI
/// `--thinking` tokens; `max` is an alias for `xhigh`, as elsewhere in pz.
pub const Thinking = enum {
    off,
    minimal,
    low,
    medium,
    high,
    xhigh,
    adaptive,
};

const thinking_table = [_]struct { name: []const u8, level: Thinking }{
    .{ .name = "off", .level = .off },
    .{ .name = "none", .level = .off },
    .{ .name = "disabled", .level = .off },
    .{ .name = "minimal", .level = .minimal },
    .{ .name = "min", .level = .minimal },
    .{ .name = "low", .level = .low },
    .{ .name = "medium", .level = .medium },
    .{ .name = "med", .level = .medium },
    .{ .name = "high", .level = .high },
    .{ .name = "xhigh", .level = .xhigh },
    .{ .name = "max", .level = .xhigh },
    .{ .name = "adaptive", .level = .adaptive },
    .{ .name = "auto", .level = .adaptive },
};

/// How strongly a pattern matched. The enum order *is* the ranking order:
/// `exact` beats `provider_exact`, which beats `glob`, and so on.
pub const Rank = enum(u8) {
    none = 0,
    provider_fuzzy = 1,
    fuzzy = 2,
    provider_glob = 3,
    glob = 4,
    provider_exact = 5,
    exact = 6,
};

/// One entry of a provider's model registry.
pub const Model = struct {
    provider: []const u8,
    id: []const u8,
};

/// One selected model plus its position in the input registry, used to order
/// results without touching the models themselves.
const Hit = struct {
    rank: Rank,
    index: usize,
};

pub const ParseError = error{
    /// The pattern was empty, whitespace-only, or had an empty side of `/`.
    EmptyPattern,
    /// A comma-separated list held no usable pattern.
    EmptyList,
};

pub const Pattern = struct {
    /// The original trimmed text, kept for diagnostics and cycle labels.
    raw: []const u8,
    /// Text before the first `/`, or null when the pattern is unqualified.
    provider: ?[]const u8,
    /// The model-id part: the pattern minus any provider prefix and
    /// `:thinking` suffix.
    id: []const u8,
    /// The stripped `:thinking` suffix, or null.
    thinking: ?Thinking,
    /// The pattern minus its `:thinking` suffix, trimmed. The text a literal
    /// entry keeps when nothing in the registry matches it.
    body: []const u8,
    /// True when the id part, or a provider qualifier, carries `*` or `?`.
    /// Only glob patterns skip the fuzzy substring fallback.
    glob: bool,

    pub fn parse(raw: []const u8) ParseError!Pattern {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyPattern;

        var body = trimmed;
        var thinking: ?Thinking = null;
        if (std.mem.lastIndexOfScalar(u8, body, ':')) |ci| {
            if (parseThinking(body[ci + 1 ..])) |level| {
                thinking = level;
                body = std.mem.trimEnd(u8, body[0..ci], " \t\r\n");
            }
        }
        if (body.len == 0) return error.EmptyPattern;

        var provider: ?[]const u8 = null;
        var id = body;
        if (std.mem.indexOfScalar(u8, body, '/')) |si| {
            provider = body[0..si];
            id = body[si + 1 ..];
            if (provider.?.len == 0 or id.len == 0) return error.EmptyPattern;
        }

        return .{
            .raw = trimmed,
            .provider = provider,
            .id = id,
            .thinking = thinking,
            .body = body,
            .glob = isGlob(id) or (provider != null and isGlob(provider.?)),
        };
    }

    /// Best rank this pattern gives `m`, or `.none` when it does not match.
    pub fn rank(self: Pattern, m: Model) Rank {
        if (self.provider) |qualifier| {
            // A provider qualifier is a hard filter, not a ranking signal.
            if (!qualifierMatch(qualifier, m.provider)) return .none;
        }

        var best: Rank = .none;
        best = stronger(best, textRank(self.id, m.id, false));
        if (self.provider == null) {
            // Unqualified patterns also search the provider name, so a bare
            // `openai` lists the OpenAI models.
            best = stronger(best, textRank(self.id, m.provider, true));
        }
        return best;
    }

    pub fn matches(self: Pattern, m: Model) bool {
        return self.rank(m) != .none;
    }
};

/// Parse a comma-separated `--models` list. Blank segments are skipped so a
/// shell-assembled list like `"a,,b"` does not fail; a list with no usable
/// segment is `error.EmptyList`.
pub fn parseList(alloc: std.mem.Allocator, csv: []const u8) ![]Pattern {
    var out: std.ArrayList(Pattern) = .empty;
    errdefer out.deinit(alloc);

    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |segment| {
        if (std.mem.trim(u8, segment, " \t\r\n").len == 0) continue;
        try out.append(alloc, try Pattern.parse(segment));
    }
    if (out.items.len == 0) return error.EmptyList;
    return out.toOwnedSlice(alloc);
}

/// Every model matched by at least one pattern, each listed once.
///
/// Ordering is deterministic: strongest rank first (see `Rank`), ties broken
/// by position in `models`. No hash iteration or pointer order is involved, so
/// the same inputs always produce the same output order.
pub fn select(
    alloc: std.mem.Allocator,
    models: []const Model,
    patterns: []const Pattern,
) ![]Model {
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(alloc);
    try hits.ensureTotalCapacity(alloc, models.len);

    for (models, 0..) |m, i| {
        var best: Rank = .none;
        for (patterns) |p| {
            best = stronger(best, p.rank(m));
        }
        if (best != .none) try hits.append(alloc, .{ .rank = best, .index = i });
    }

    // Insertion sort: stable and cheap at registry sizes.
    std.sort.insertion(Hit, hits.items, {}, lessHit);

    const out = try alloc.alloc(Model, hits.items.len);
    for (hits.items, out) |h, *slot| slot.* = models[h.index];
    return out;
}

/// `--list-models [search]`. A null or blank needle lists everything in
/// registry order; anything else is parsed as one pattern and ranked.
pub fn search(
    alloc: std.mem.Allocator,
    models: []const Model,
    needle: ?[]const u8,
) ![]Model {
    const raw = needle orelse return alloc.dupe(Model, models);
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return alloc.dupe(Model, models);
    const pattern = try Pattern.parse(raw);
    return select(alloc, models, &.{pattern});
}

fn parseThinking(token: []const u8) ?Thinking {
    for (thinking_table) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, token)) return entry.level;
    }
    return null;
}

fn lessHit(_: void, a: Hit, b: Hit) bool {
    if (a.rank != b.rank) return @intFromEnum(a.rank) > @intFromEnum(b.rank);
    return a.index < b.index;
}

/// Rank comparison: the enum's declaration order is its strength order.
fn stronger(a: Rank, b: Rank) Rank {
    return if (@intFromEnum(a) >= @intFromEnum(b)) a else b;
}

fn isGlob(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?") != null;
}

fn qualifierMatch(qualifier: []const u8, provider: []const u8) bool {
    if (isGlob(qualifier)) return globMatch(qualifier, provider);
    return std.ascii.eqlIgnoreCase(qualifier, provider);
}

/// exact > glob > fuzzy for one side of the match; `none` when nothing hits.
fn textRank(pattern: []const u8, text: []const u8, provider_side: bool) Rank {
    if (std.ascii.eqlIgnoreCase(pattern, text)) {
        return if (provider_side) .provider_exact else .exact;
    }
    if (isGlob(pattern)) {
        if (globMatch(pattern, text)) return if (provider_side) .provider_glob else .glob;
        return .none;
    }
    // Fuzzy fallback: a non-glob pattern is a case-insensitive substring test.
    if (containsIgnoreCase(text, pattern)) {
        return if (provider_side) .provider_fuzzy else .fuzzy;
    }
    return .none;
}

/// `*` matches any run of bytes, `?` exactly one; comparisons fold ASCII case.
/// Backtracks to the most recent `*`, so patterns with several stars stay
/// linear in practice without recursion.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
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
        } else if (p < pattern.len and
            (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t])))
        {
            p += 1;
            t += 1;
        } else if (have_star) {
            // Let the last `*` swallow one more byte and retry.
            star_t += 1;
            t = star_t;
            p = star_p + 1;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// --- tests -----------------------------------------------------------------

const all_models = [_]Model{
    .{ .provider = "anthropic", .id = "claude-sonnet-4-5" },
    .{ .provider = "anthropic", .id = "claude-opus-4-1" },
    .{ .provider = "openai", .id = "gpt-4o" },
    .{ .provider = "openai", .id = "gpt-4o-mini" },
    .{ .provider = "ollama", .id = "llama3:8b" },
};

/// Render a selection as `provider/id|provider/id` so ordering is assertable
/// as one scalar string.
fn render(alloc: std.mem.Allocator, models: []const Model) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    for (models, 0..) |m, i| {
        if (i != 0) try w.writeByte('|');
        try w.print("{s}/{s}", .{ m.provider, m.id });
    }
    return out.toOwnedSlice();
}

fn expectSelection(
    models: []const Model,
    patterns: []const []const u8,
    expected: []const u8,
) !void {
    const alloc = std.testing.allocator;
    const parsed = try alloc.alloc(Pattern, patterns.len);
    defer alloc.free(parsed);
    for (patterns, parsed) |raw, *p| p.* = try Pattern.parse(raw);

    const got = try select(alloc, models, parsed);
    defer alloc.free(got);
    const text = try render(alloc, got);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "parse rejects empty, whitespace-only and half-qualified patterns" {
    try std.testing.expectError(error.EmptyPattern, Pattern.parse(""));
    try std.testing.expectError(error.EmptyPattern, Pattern.parse("   "));
    try std.testing.expectError(error.EmptyPattern, Pattern.parse("\t\r\n"));
    try std.testing.expectError(error.EmptyPattern, Pattern.parse(":high"));
    try std.testing.expectError(error.EmptyPattern, Pattern.parse("/claude"));
    try std.testing.expectError(error.EmptyPattern, Pattern.parse("anthropic/"));
    try std.testing.expectError(error.EmptyPattern, Pattern.parse("claude:high/"));
}

test "parse strips a known thinking suffix and trims it off matching" {
    const p = try Pattern.parse("  anthropic/claude-sonnet-4-5:high  ");
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4-5:high", p.raw);
    try std.testing.expectEqualStrings("anthropic", p.provider.?);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", p.id);
    try std.testing.expectEqual(Thinking.high, p.thinking.?);

    // The suffix must not take part in matching: the bare id scores exact,
    // and an id that still carries the text only degrades to fuzzy.
    try std.testing.expectEqual(Rank.exact, p.rank(.{ .provider = "anthropic", .id = "claude-sonnet-4-5" }));
    try std.testing.expectEqual(Rank.fuzzy, p.rank(.{ .provider = "anthropic", .id = "claude-sonnet-4-5:high" }));
}

test "parse maps thinking aliases and folds case" {
    try std.testing.expectEqual(Thinking.xhigh, (try Pattern.parse("gpt-4:max")).thinking.?);
    try std.testing.expectEqual(Thinking.xhigh, (try Pattern.parse("gpt-4:XHIGH")).thinking.?);
    try std.testing.expectEqual(Thinking.off, (try Pattern.parse("gpt-4:Off")).thinking.?);
    try std.testing.expectEqual(Thinking.adaptive, (try Pattern.parse("gpt-4:auto")).thinking.?);
    try std.testing.expectEqual(Thinking.medium, (try Pattern.parse("gpt-4:med")).thinking.?);
}

test "parse keeps colons that are not thinking tokens" {
    const p = try Pattern.parse("ollama/llama3:8b");
    try std.testing.expect(p.thinking == null);
    try std.testing.expectEqualStrings("llama3:8b", p.id);
    try std.testing.expectEqual(Rank.exact, p.rank(.{ .provider = "ollama", .id = "llama3:8b" }));
    // A bogus level is not a thinking suffix either; it stays part of the id.
    const q = try Pattern.parse("ollama/llama3:banana");
    try std.testing.expect(q.thinking == null);
    try std.testing.expectEqualStrings("llama3:banana", q.id);
}

test "glob honors ? and * case-insensitively" {
    const p = try Pattern.parse("CLAUDE-SONNET-4-?");
    try std.testing.expect(p.glob);
    try std.testing.expect(p.matches(.{ .provider = "anthropic", .id = "claude-sonnet-4-5" }));
    try std.testing.expect(!p.matches(.{ .provider = "anthropic", .id = "claude-sonnet-4-55" }));

    const star = try Pattern.parse("*-opus-*");
    try std.testing.expect(star.matches(.{ .provider = "anthropic", .id = "claude-opus-4-1" }));
    try std.testing.expect(!star.matches(.{ .provider = "anthropic", .id = "claude-sonnet-4-5" }));

    // `*` also spans the empty string.
    const all = try Pattern.parse("*");
    try std.testing.expectEqual(Rank.exact, all.rank(.{ .provider = "x", .id = "*" }));
    try std.testing.expect(all.matches(.{ .provider = "x", .id = "" }));
}

test "glob backtracks across multiple stars" {
    const p = try Pattern.parse("*A*B*C*");
    try std.testing.expect(p.matches(.{ .provider = "p", .id = "xxaxxBxxcxx" }));
    try std.testing.expect(p.matches(.{ .provider = "p", .id = "abc" }));
    try std.testing.expect(!p.matches(.{ .provider = "p", .id = "acb" }));

    // A trailing mismatch after the last star must fail rather than pass.
    const tail = try Pattern.parse("*sonnet");
    try std.testing.expect(tail.matches(.{ .provider = "p", .id = "claude-3-5-sonnet" }));
    try std.testing.expect(!tail.matches(.{ .provider = "p", .id = "sonnet-claude" }));
}

test "a glob pattern never falls back to substring matching" {
    // `claude-*` is a glob, so `gpt-4` must not sneak in via the fuzzy path.
    const p = try Pattern.parse("claude-*");
    try std.testing.expect(!p.matches(.{ .provider = "openai", .id = "gpt-4-claude-ish" }));
    try std.testing.expect(Rank.none == p.rank(.{ .provider = "openai", .id = "gpt-4" }));
}

test "fuzzy fallback is a case-insensitive substring test" {
    const p = try Pattern.parse("SONNET");
    try std.testing.expect(!p.glob);
    try std.testing.expectEqual(Rank.fuzzy, p.rank(.{ .provider = "anthropic", .id = "claude-3-5-sonnet-20241022" }));
    try std.testing.expectEqual(Rank.none, p.rank(.{ .provider = "openai", .id = "gpt-4o" }));
}

test "rank prefers exact over glob over fuzzy" {
    const m: Model = .{ .provider = "anthropic", .id = "claude-sonnet-4-5" };
    try std.testing.expectEqual(Rank.exact, (try Pattern.parse("claude-sonnet-4-5")).rank(m));
    try std.testing.expectEqual(Rank.glob, (try Pattern.parse("claude-sonnet-4-*")).rank(m));
    try std.testing.expectEqual(Rank.fuzzy, (try Pattern.parse("sonnet-4")).rank(m));
    try std.testing.expectEqual(Rank.none, (try Pattern.parse("haiku")).rank(m));
}

test "provider qualifier is a hard filter and is case-insensitive" {
    const p = try Pattern.parse("ANTHROPIC/claude-*");
    try std.testing.expectEqualStrings("ANTHROPIC", p.provider.?);
    try std.testing.expect(p.matches(.{ .provider = "anthropic", .id = "claude-opus-4-1" }));
    try std.testing.expectEqual(Rank.none, p.rank(.{ .provider = "openai", .id = "claude-opus-4-1" }));
    try std.testing.expectEqual(Rank.none, p.rank(.{ .provider = "", .id = "claude-opus-4-1" }));

    // The qualifier is exact, but the id part still falls back to fuzzy:
    // `anthropic/claude-opus` must reach `claude-opus-4-1`.
    try std.testing.expectEqual(
        Rank.fuzzy,
        (try Pattern.parse("anthropic/claude-opus")).rank(.{ .provider = "anthropic", .id = "claude-opus-4-1" }),
    );
    try std.testing.expectEqual(
        Rank.exact,
        (try Pattern.parse("anthropic/claude-opus")).rank(.{ .provider = "anthropic", .id = "claude-opus" }),
    );
    try std.testing.expectEqual(
        Rank.none,
        (try Pattern.parse("anthropic/claude-opus")).rank(.{ .provider = "openai", .id = "claude-opus" }),
    );
}

test "provider qualifier may itself be a glob" {
    const p = try Pattern.parse("*/gpt-4o");
    try std.testing.expect(p.glob);
    try std.testing.expect(p.matches(.{ .provider = "openai", .id = "gpt-4o" }));
    try std.testing.expect(p.matches(.{ .provider = "azure", .id = "gpt-4o" }));
    // The qualifier glob admits every provider; the id still has to match.
    try std.testing.expect(!p.matches(.{ .provider = "azure", .id = "o1-preview" }));

    const two = try Pattern.parse("open?i/gpt-*");
    try std.testing.expect(two.matches(.{ .provider = "openai", .id = "gpt-4o" }));
    try std.testing.expect(!two.matches(.{ .provider = "azure", .id = "gpt-4o" }));
}

test "unqualified patterns also match the provider name" {
    const p = try Pattern.parse("openai");
    try std.testing.expectEqual(Rank.provider_exact, p.rank(.{ .provider = "openai", .id = "gpt-4o" }));
    // ...but an id that contains it still wins on the id side.
    try std.testing.expectEqual(Rank.fuzzy, p.rank(.{ .provider = "anthropic", .id = "openai-tuned" }));

    // A fuzzy id hit outranks a fuzzy provider hit.
    const both = try Pattern.parse("open");
    try std.testing.expectEqual(Rank.fuzzy, both.rank(.{ .provider = "openai", .id = "open-gpt" }));
    try std.testing.expectEqual(Rank.provider_fuzzy, both.rank(.{ .provider = "openai", .id = "gpt-4o" }));
}

test "parseList splits on commas, trims, and skips blank segments" {
    const alloc = std.testing.allocator;
    const list = try parseList(alloc, " claude-* , , gpt-4o:high ");
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("claude-*", list[0].id);
    try std.testing.expectEqualStrings("gpt-4o", list[1].id);
    try std.testing.expectEqual(Thinking.high, list[1].thinking.?);
}

test "parseList errors when the list holds no usable pattern" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.EmptyList, parseList(alloc, ""));
    try std.testing.expectError(error.EmptyList, parseList(alloc, " , ,\t"));
    try std.testing.expectError(error.EmptyPattern, parseList(alloc, "claude-*,:high"));
}

test "select ranks strongest first and lists each model once" {
    // `claude-sonnet-4-5` matches two patterns but is emitted once, and the
    // exact hits lead the fuzzy one.
    try expectSelection(
        &all_models,
        &.{ "*sonnet*", "gpt-4o", "claude-sonnet-4-5" },
        "anthropic/claude-sonnet-4-5|openai/gpt-4o|openai/gpt-4o-mini",
    );
}

test "select keeps registry order within one rank" {
    try expectSelection(
        &all_models,
        &.{ "*" },
        "anthropic/claude-sonnet-4-5|anthropic/claude-opus-4-1|openai/gpt-4o|openai/gpt-4o-mini|ollama/llama3:8b",
    );
    try expectSelection(&all_models, &.{ "no-such-model" }, "");
}

test "select honours provider qualifiers across patterns" {
    try expectSelection(
        &all_models,
        &.{ "openai/*", "ollama/*" },
        "openai/gpt-4o|openai/gpt-4o-mini|ollama/llama3:8b",
    );
}

test "select output is stable across repeated runs" {
    const alloc = std.testing.allocator;
    const patterns = try parseList(alloc, "gpt*,*-sonnet-*,openai");
    defer alloc.free(patterns);
    const first = try select(alloc, &all_models, patterns);
    defer alloc.free(first);
    const first_text = try render(alloc, first);
    defer alloc.free(first_text);

    for (0..4) |_| {
        const again = try select(alloc, &all_models, patterns);
        defer alloc.free(again);
        const again_text = try render(alloc, again);
        defer alloc.free(again_text);
        try std.testing.expectEqualStrings(first_text, again_text);
    }
}

test "search with a null or blank needle lists everything in registry order" {
    const alloc = std.testing.allocator;
    const expected = "anthropic/claude-sonnet-4-5|anthropic/claude-opus-4-1|openai/gpt-4o|openai/gpt-4o-mini|ollama/llama3:8b";

    const none = try search(alloc, &all_models, null);
    defer alloc.free(none);
    const none_text = try render(alloc, none);
    defer alloc.free(none_text);
    try std.testing.expectEqualStrings(expected, none_text);

    const blank = try search(alloc, &all_models, "   ");
    defer alloc.free(blank);
    const blank_text = try render(alloc, blank);
    defer alloc.free(blank_text);
    try std.testing.expectEqualStrings(expected, blank_text);

    const empty = try search(alloc, &all_models, "");
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, all_models.len), empty.len);
}

test "search narrows by id, by provider and by thinking-stripped pattern" {
    const alloc = std.testing.allocator;

    const by_id = try search(alloc, &all_models, "SONNET");
    defer alloc.free(by_id);
    const by_id_text = try render(alloc, by_id);
    defer alloc.free(by_id_text);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4-5", by_id_text);

    const by_provider = try search(alloc, &all_models, "openai");
    defer alloc.free(by_provider);
    const by_provider_text = try render(alloc, by_provider);
    defer alloc.free(by_provider_text);
    try std.testing.expectEqualStrings("openai/gpt-4o|openai/gpt-4o-mini", by_provider_text);

    // The `:high` suffix is stripped, so this is the same as searching
    // `gpt-4o`; `-mini` still fuzzy-matches but sorts behind the exact hit.
    const with_suffix = try search(alloc, &all_models, "gpt-4o:high");
    defer alloc.free(with_suffix);
    const with_suffix_text = try render(alloc, with_suffix);
    defer alloc.free(with_suffix_text);
    try std.testing.expectEqualStrings("openai/gpt-4o|openai/gpt-4o-mini", with_suffix_text);
}

test "search returns nothing for a pattern that matches nothing" {
    const alloc = std.testing.allocator;
    const got = try search(alloc, &all_models, "mistral-large");
    defer alloc.free(got);
    try std.testing.expectEqual(@as(usize, 0), got.len);
}

test "globMatch rejects non-matching shapes directly" {
    try std.testing.expect(!globMatch("a*c", "a"));
    try std.testing.expect(!globMatch("abc", "abd"));
    try std.testing.expect(globMatch("", ""));
    try std.testing.expect(!globMatch("", "a"));
    try std.testing.expect(globMatch("**", "anything"));
    try std.testing.expect(globMatch("*", "anything!"));
}

test "containsIgnoreCase handles degenerate needles" {
    try std.testing.expect(containsIgnoreCase("", ""));
    try std.testing.expect(containsIgnoreCase("abc", ""));
    try std.testing.expect(!containsIgnoreCase("", "a"));
    try std.testing.expect(!containsIgnoreCase("ab", "abc"));
    try std.testing.expect(containsIgnoreCase("GPT-4O", "gpt-4o"));
}