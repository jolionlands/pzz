//! The export ranking of the owner's `pi-blackhole` 0.5.3 package (row P17,
//! part D).
//!
//! `/blackhole-export` distills the project's observational memory into one
//! markdown artifact (`src/commands/blackhole-export.ts:18-190`). The artifact
//! is ranked by four families of heuristics, all in the package's own
//! TypeScript (`src/project-recall/dedup.ts`, `src/project-recall/format-export.ts`):
//!
//!   * **SimHash** (`dedup.ts:426-464`): a 64-bit FNV-1a locality-sensitive
//!     fingerprint of a token list, used to prune candidate pairs before the
//!     expensive similarity tests and to gate the reflection-wins suppression;
//!   * **Sørensen-Dice** (`dedup.ts:548-558`): `2|A∩B| / (|A|+|B|)` over the
//!     stemmed, stop-word-stripped token sets, the measure the clustering and
//!     the topic graph threshold on;
//!   * **c-TF-IDF** (`format-export.ts:659-765`): the class-based TF-IDF that
//!     labels a topic group when no ordered bigram dominates it;
//!   * **tier-weighted recency** (`format-export.ts:41-49`, `:92-99`,
//!     `:172-187`, `:227-242`): the relevance tier is the primary rank input and
//!     `1/(1+days)^exp` (critical 0.25 … low 0.34) modulates within a tier.
//!
//! This module is the native port of those families with the package's
//! constants and its order of operations. Where JavaScript's semantics decide
//! an output, the port reproduces them rather than their Zig equivalents:
//!
//!   * `Map`/`Set` iterate in insertion order and `Array.prototype.sort` is
//!     stable, so every place the package iterates a map or sorts a list keeps
//!     the first-seen order (`StringArrayHashMapUnmanaged`, `std.sort.block`);
//!   * `String.prototype.localeCompare` breaks the score ties of the tier
//!     sections; the port reproduces ICU's root collation for ASCII
//!     (`compareCollation`);
//!   * `Date.parse` reads a zoneless timestamp in the *local* zone, and the
//!     observer writes `YYYY-MM-DD HH:MM` local stamps, so the zone is an input
//!     (`Zone`) rather than an assumption;
//!   * `.length` counts UTF-16 code units, and `\s`, `trim` and `split(/\s+/)`
//!     use JavaScript's whitespace set (`isJsSpace`).
//!
//! The expected values in `blackhole_export_oracle.json` were produced by
//! running the package's own `dedup.ts` and `format-export.ts` under Node (see
//! the fixture's provenance note), so every comparison in the tests is the
//! package's own output.
const std = @import("std");
const regex = @import("../../regex.zig");
const pi = @import("../../session/pi_format.zig");
const bh = @import("blackhole.zig");

const Allocator = std.mem.Allocator;

/// The relevance tier of an observation (`src/om/ledger/types.ts:12-17`).
pub const Relevance = bh.Relevance;

// ---------------------------------------------------------------------------
// The package's constants.
// ---------------------------------------------------------------------------

/// `NORM_CAP` (`dedup.ts:17`).
pub const norm_cap: usize = 600;
/// `FUZZY_THRESHOLD` (`dedup.ts:18`).
pub const fuzzy_threshold: f64 = 0.88;
/// `SORENSEN_FUZZY_THRESHOLD` (`dedup.ts:19`).
pub const sorensen_fuzzy_threshold: f64 = 0.7;
/// `SORENSEN_MIN_LEVENSHTEIN` (`dedup.ts:20`).
pub const sorensen_min_levenshtein: f64 = 0.45;
/// The SimHash Hamming distance above which two token sets of at least four
/// tokens are not compared further (`dedup.ts:716-722`).
pub const sorensen_simhash_prune: u32 = 26;

/// `RECENCY_DECAY_EXP` (`format-export.ts:42`).
pub const recency_decay_exp: f64 = 0.3;
/// `COVERAGE_WEIGHT` (`format-export.ts:51`).
pub const coverage_weight: f64 = 0.3;
/// `CONSENSUS_WEIGHT` (`format-export.ts:53`).
pub const consensus_weight: f64 = 0.2;
/// `BURST_PENALTY_WEIGHT` (`format-export.ts:55`).
pub const burst_penalty_weight: f64 = 0.15;
/// `LENGTH_WEIGHT` (`format-export.ts:57`).
pub const length_weight: f64 = 0.08;
/// `TOPIC_SIMILARITY_THRESHOLD` (`format-export.ts:63`).
pub const topic_similarity_threshold: f64 = 0.25;
/// `TOPIC_SPLIT_STEP` (`format-export.ts:65`).
pub const topic_split_step: f64 = 0.1;
/// `MAX_COMPONENT_SIZE` (`format-export.ts:67`).
pub const max_component_size: usize = 30;
/// `MAX_SPLIT_DEPTH` (`format-export.ts:69`).
pub const max_split_depth: usize = 6;
/// `MIN_TOPIC_SIZE` (`format-export.ts:71`).
pub const min_topic_size: usize = 5;
/// `SUPPRESS_SORENSEN_THRESHOLD` (`format-export.ts:323`).
pub const suppress_sorensen_threshold: f64 = 0.85;
/// `SUPPRESS_SIMHASH_HAMMING` (`format-export.ts:325`).
pub const suppress_simhash_hamming: u32 = 12;

/// `TIER_WEIGHT` (`format-export.ts:33-38`).
pub fn tierWeight(tier: Relevance) f64 {
    return switch (tier) {
        .critical => 4,
        .high => 3,
        .medium => 2,
        .low => 1,
    };
}

/// `TIER_DECAY_EXP` (`format-export.ts:44-49`).
pub fn tierDecayExp(tier: Relevance) f64 {
    return switch (tier) {
        .critical => 0.25,
        .high => 0.28,
        .medium => 0.31,
        .low => 0.34,
    };
}

/// `TIER_ORDER` (`format-export.ts:39`).
pub const tier_order = [_]Relevance{ .critical, .high, .medium, .low };

// ---------------------------------------------------------------------------
// The word lists.
// ---------------------------------------------------------------------------

/// `STOP_WORDS` (`dedup.ts:26-156`): the tokens stripped before similarity
/// scoring.
pub const stop_words = [_][]const u8{
    "user",    "agent",   "assistant", "critical", "high",    "medium",  "low",     "home",    "projects", "github",
    "git",     "the",     "a",         "an",       "to",      "of",      "in",      "for",     "on",       "is",
    "are",     "was",     "were",      "be",       "been",    "being",   "it",      "its",     "this",     "that",
    "these",   "those",   "and",       "but",      "or",      "with",    "at",      "from",    "as",       "into",
    "through", "during",  "before",    "after",    "above",   "below",   "between", "out",     "off",      "over",
    "under",   "again",   "further",   "then",     "once",    "here",    "there",   "when",    "where",    "why",
    "how",     "all",     "any",       "each",     "every",   "both",    "few",     "more",    "most",     "other",
    "some",    "such",    "no",        "nor",      "not",     "only",    "own",     "same",    "so",       "than",
    "too",     "very",    "just",      "about",    "also",    "because", "until",   "while",   "which",    "who",
    "whom",    "i",       "me",        "my",       "we",      "our",     "you",     "your",    "he",       "she",
    "they",    "them",    "their",     "have",     "has",     "had",     "do",      "does",    "did",      "will",
    "would",   "could",   "should",    "may",      "might",   "can",     "shall",   "need",    "used",     "using",
    "one",     "two",     "new",       "old",      "via",     "per",     "etc",
};

const stop_set = std.StaticStringMap(void).initComptime(blk: {
    var kvs: [stop_words.len]struct { []const u8 } = undefined;
    for (stop_words, 0..) |word, i| kvs[i] = .{word};
    break :blk kvs;
});

/// `TOPIC_STOP_WORDS` (`format-export.ts:431-486`): the tokens of the
/// compaction artifacts and agent meta-utterances stripped from topic token
/// sets.
pub const topic_stop_words = [_][]const u8{
    "changes",    "compaction", "files",      "goal",      "original",  "session",  "summary",   "let",
    "reading",    "examining",  "looking",    "need",      "going",     "want",     "instructs", "instructed",
    "stated",     "decided",    "completed",  "implemented", "updated", "created",  "rewrote",   "fixed",
    "added",      "removed",    "identified", "confirmed", "verified",  "proposed", "diagnosed", "began",
    "begun",      "branch",     "branches",   "main",      "feat",      "fix",      "chore",     "commit",
    "commits",    "insertion",  "insertions", "deletion",  "deletions", "diff",     "pr",        "file",
    "code",       "docs",       "document",
};

const topic_stop_set = std.StaticStringMap(void).initComptime(blk: {
    var kvs: [topic_stop_words.len]struct { []const u8 } = undefined;
    for (topic_stop_words, 0..) |word, i| kvs[i] = .{word};
    break :blk kvs;
});

/// `TECHNICAL_ROOTS` (`dedup.ts:162-276`): the root a technical verb, noun or
/// modifier shares with its variants.
pub const technical_roots = [_][2][]const u8{
    .{ "initialize", "init" },          .{ "initialization", "init" },      .{ "initialized", "init" },
    .{ "initializes", "init" },         .{ "initializer", "init" },         .{ "configure", "config" },
    .{ "configuration", "config" },     .{ "configuring", "config" },       .{ "configured", "config" },
    .{ "configures", "config" },        .{ "authenticate", "auth" },        .{ "authentication", "auth" },
    .{ "authenticated", "auth" },       .{ "authenticates", "auth" },       .{ "synchronous", "sync" },
    .{ "synchronized", "sync" },        .{ "synchronization", "sync" },     .{ "synchronize", "sync" },
    .{ "synchronizing", "sync" },       .{ "deprecate", "deprec" },         .{ "deprecation", "deprec" },
    .{ "deprecated", "deprec" },        .{ "deprecates", "deprec" },        .{ "allocate", "alloc" },
    .{ "allocation", "alloc" },         .{ "allocated", "alloc" },          .{ "allocator", "alloc" },
    .{ "destructure", "destruct" },     .{ "destructured", "destruct" },    .{ "destructuring", "destruct" },
    .{ "destructor", "destruct" },      .{ "destruction", "destruct" },     .{ "validate", "valid" },
    .{ "validation", "valid" },         .{ "validator", "valid" },          .{ "validated", "valid" },
    .{ "validates", "valid" },          .{ "validating", "valid" },         .{ "sanitize", "sanit" },
    .{ "sanitization", "sanit" },       .{ "sanitized", "sanit" },          .{ "sanitizer", "sanit" },
    .{ "normalize", "normal" },         .{ "normalization", "normal" },     .{ "normalized", "normal" },
    .{ "normalizer", "normal" },        .{ "refactor", "refactor" },        .{ "refactored", "refactor" },
    .{ "refactoring", "refactor" },     .{ "refactors", "refactor" },       .{ "rebase", "rebas" },
    .{ "rebasing", "rebas" },           .{ "rebased", "rebas" },            .{ "serialize", "serializ" },
    .{ "serialization", "serializ" },   .{ "serialized", "serializ" },      .{ "serializer", "serializ" },
    .{ "serializers", "serializ" },     .{ "optimize", "optim" },           .{ "optimization", "optim" },
    .{ "optimized", "optim" },          .{ "optimizer", "optim" },          .{ "compress", "compress" },
    .{ "compression", "compress" },     .{ "compressed", "compress" },      .{ "compressor", "compress" },
    .{ "transpile", "transpil" },       .{ "transpilation", "transpil" },   .{ "transpiled", "transpil" },
    .{ "transpiler", "transpil" },      .{ "migrate", "migrat" },           .{ "migration", "migrat" },
    .{ "migrated", "migrat" },          .{ "migrates", "migrat" },          .{ "migrating", "migrat" },
    .{ "subscribe", "subscrib" },       .{ "subscription", "subscrib" },    .{ "subscribed", "subscrib" },
    .{ "subscriber", "subscrib" },      .{ "resolve", "resolv" },           .{ "resolution", "resolv" },
    .{ "resolved", "resolv" },          .{ "resolver", "resolv" },          .{ "implement", "implement" },
    .{ "implementation", "implement" }, .{ "implemented", "implement" },    .{ "implementer", "implement" },
    .{ "execute", "execut" },           .{ "execution", "execut" },         .{ "executed", "execut" },
    .{ "executor", "execut" },          .{ "executable", "execut" },        .{ "register", "regist" },
    .{ "registration", "regist" },      .{ "registered", "regist" },        .{ "registry", "regist" },
    .{ "registrar", "regist" },         .{ "compact", "compact" },          .{ "compaction", "compact" },
    .{ "compacted", "compact" },        .{ "compactor", "compact" },        .{ "prune", "prun" },
    .{ "pruning", "prun" },             .{ "pruned", "prun" },              .{ "pruner", "prun" },
    .{ "reflect", "reflect" },          .{ "reflection", "reflect" },       .{ "reflector", "reflect" },
    .{ "reflected", "reflect" },        .{ "observe", "observ" },           .{ "observation", "observ" },
    .{ "observer", "observ" },          .{ "observed", "observ" },
};

const roots_map = std.StaticStringMap([]const u8).initComptime(blk: {
    var kvs: [technical_roots.len]struct { []const u8, []const u8 } = undefined;
    for (technical_roots, 0..) |pair, i| kvs[i] = .{ pair[0], pair[1] };
    break :blk kvs;
});

/// The contractions both tokenizers expand (`dedup.ts:369-397`, `:468-496`).
const contractions = [_][2][]const u8{
    .{ "don't", "do not" },       .{ "can't", "cannot" },       .{ "won't", "will not" },
    .{ "isn't", "is not" },       .{ "aren't", "are not" },     .{ "wasn't", "was not" },
    .{ "weren't", "were not" },   .{ "hasn't", "has not" },     .{ "haven't", "have not" },
    .{ "hadn't", "had not" },     .{ "doesn't", "does not" },   .{ "didn't", "did not" },
    .{ "couldn't", "could not" }, .{ "shouldn't", "should not" }, .{ "wouldn't", "would not" },
    .{ "mustn't", "must not" },   .{ "needn't", "need not" },   .{ "it's", "it is" },
    .{ "that's", "that is" },     .{ "what's", "what is" },     .{ "there's", "there is" },
    .{ "here's", "here is" },     .{ "how's", "how is" },       .{ "who's", "who is" },
    .{ "i'm", "i am" },           .{ "you're", "you are" },     .{ "we're", "we are" },
    .{ "they're", "they are" },
};

// ---------------------------------------------------------------------------
// JavaScript's text semantics.
// ---------------------------------------------------------------------------

const Decoded = struct { cp: u21, len: u3 };

/// One code point of UTF-8 text. A byte that does not start a valid sequence is
/// U+FFFD of length one, the way a lossy decode would read it.
fn decode(s: []const u8, i: usize) Decoded {
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const need: usize = if (b0 >= 0xF0 and b0 < 0xF5) 4 else if (b0 >= 0xE0) 3 else if (b0 >= 0xC2 and b0 < 0xE0) 2 else 0;
    if (need == 0 or i + need > s.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(s[i .. i + need]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = @intCast(need) };
}

/// The characters JavaScript's `\s`, `trim()` and `split(/\s+/)` treat as
/// white space: the ECMAScript WhiteSpace and LineTerminator sets.
pub fn isJsSpace(cp: u21) bool {
    return switch (cp) {
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        0x2000...0x200A => true,
        else => false,
    };
}

/// `string.length`: the UTF-16 code units of UTF-8 text.
pub fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = decode(s, i);
        n += if (d.cp >= 0x10000) 2 else 1;
        i += d.len;
    }
    return n;
}

/// `flatten` (`format-export.ts:244-246`): `content.replace(/\s+/g, " ").trim()`.
pub fn flatten(arena: Allocator, content: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending = false;
    var i: usize = 0;
    while (i < content.len) {
        const d = decode(content, i);
        if (isJsSpace(d.cp)) {
            pending = out.items.len > 0;
        } else {
            if (pending) try out.append(arena, ' ');
            pending = false;
            try out.appendSlice(arena, content[i .. i + d.len]);
        }
        i += d.len;
    }
    return out.items;
}

fn isWordByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != y) return false;
    }
    return true;
}

/// The contraction expansion both tokenizers run first (`dedup.ts:369-397`):
/// each `\bdon't\b`-style pattern, case-insensitively, becomes its two words.
pub fn expandContractions(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (isWordByte(text[i]) and (i == 0 or !isWordByte(text[i - 1]))) {
            var matched = false;
            for (contractions) |pair| {
                const from = pair[0];
                if (text.len - i < from.len) continue;
                if (!eqIgnoreCase(text[i .. i + from.len], from)) continue;
                const after = i + from.len;
                if (after < text.len and isWordByte(text[after])) continue;
                try out.appendSlice(arena, pair[1]);
                i = after;
                matched = true;
                break;
            }
            if (matched) continue;
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

/// What `toLowerCase().replace(/[^a-z0-9\s]/g, " ")` leaves of one code point:
/// a lowercase ASCII letter or digit, or a space. Two code points lower-case
/// into ASCII: U+212A KELVIN SIGN into `k`, and U+0130 into `i` plus a
/// combining dot that the replace turns into a space.
fn appendFolded(arena: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) {
            try out.append(arena, c);
        } else if (c >= 'A' and c <= 'Z') {
            try out.append(arena, c + ('a' - 'A'));
        } else {
            try out.append(arena, ' ');
        }
        return;
    }
    if (cp == 0x212A) {
        try out.append(arena, 'k');
    } else if (cp == 0x0130) {
        try out.appendSlice(arena, "i ");
    } else {
        try out.append(arena, ' ');
    }
}

/// `normalizeContent` (`dedup.ts:466-503`): the contractions expanded, lower
/// case, everything but letters and digits a space, the spaces collapsed and
/// trimmed, capped at `NORM_CAP` characters.
pub fn normalizeContent(arena: Allocator, content: []const u8) Allocator.Error![]const u8 {
    const expanded = try expandContractions(arena, content);
    var out: std.ArrayList(u8) = .empty;
    var pending = false;
    var i: usize = 0;
    while (i < expanded.len) {
        const d = decode(expanded, i);
        i += d.len;
        var folded: std.ArrayList(u8) = .empty;
        try appendFolded(arena, &folded, d.cp);
        for (folded.items) |c| {
            if (c == ' ') {
                pending = out.items.len > 0;
            } else {
                if (pending) try out.append(arena, ' ');
                pending = false;
                try out.append(arena, c);
            }
        }
    }
    if (out.items.len > norm_cap) return out.items[0..norm_cap];
    return out.items;
}

fn isHexToken(token: []const u8) bool {
    if (token.len < 7) return false;
    for (token) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn isDigitsToken(token: []const u8) bool {
    if (token.len == 0) return false;
    for (token) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// `tokenizeSurfaceContent` (`dedup.ts:367-415`): the normalized surface
/// tokens, before the stemmer. A camelCase boundary is split first, on the
/// original case.
pub fn tokenizeSurfaceContent(arena: Allocator, content: []const u8) Allocator.Error![]const []const u8 {
    const expanded = try expandContractions(arena, content);
    var folded: std.ArrayList(u8) = .empty;
    var prev_lower = false;
    var i: usize = 0;
    while (i < expanded.len) {
        const d = decode(expanded, i);
        i += d.len;
        if (prev_lower and d.cp >= 'A' and d.cp <= 'Z') try folded.append(arena, ' ');
        prev_lower = d.cp >= 'a' and d.cp <= 'z';
        try appendFolded(arena, &folded, d.cp);
    }
    var tokens: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, folded.items, ' ');
    while (it.next()) |token| {
        if (token.len < 3) continue;
        if (stop_set.has(token)) continue;
        if (isDigitsToken(token)) continue;
        if (isHexToken(token)) continue;
        try tokens.append(arena, token);
    }
    return tokens.items;
}

/// `stemToken` (`dedup.ts:283-359`): the widened rule-based suffix stemmer.
pub fn stemToken(arena: Allocator, token: []const u8) Allocator.Error![]const u8 {
    if (token.len <= 3) return token;
    if (roots_map.get(token)) |root| return root;
    var word: []const u8 = token;

    // Step 1: plurals and past tense / participles.
    if (std.mem.endsWith(u8, word, "sses")) {
        word = word[0 .. word.len - 2];
    } else if (std.mem.endsWith(u8, word, "ies") and word.len > 4) {
        word = try replaceTail(arena, word, 3, 'y');
    } else if (std.mem.endsWith(u8, word, "ss")) {
        // Keep "ss" (process, pass).
    } else if (std.mem.endsWith(u8, word, "s") and word.len > 3 and
        !std.mem.endsWith(u8, word, "us") and !std.mem.endsWith(u8, word, "is"))
    {
        word = word[0 .. word.len - 1];
    }

    if (std.mem.endsWith(u8, word, "eed") and word.len > 4) {
        word = word[0 .. word.len - 1];
    } else if (std.mem.endsWith(u8, word, "ed") and word.len > 4) {
        word = word[0 .. word.len - 2];
        if (std.mem.endsWith(u8, word, "i")) word = try replaceTail(arena, word, 1, 'y');
    } else if (std.mem.endsWith(u8, word, "ing") and word.len > 5) {
        word = word[0 .. word.len - 3];
        if (std.mem.endsWith(u8, word, "i")) word = try replaceTail(arena, word, 1, 'y');
    }

    // Step 2: agentive and handler nouns.
    if (word.len > 5) {
        if (std.mem.endsWith(u8, word, "ers") or std.mem.endsWith(u8, word, "ors")) {
            word = word[0 .. word.len - 3];
        } else if (std.mem.endsWith(u8, word, "er") or std.mem.endsWith(u8, word, "or")) {
            word = word[0 .. word.len - 2];
        }
    }

    // Step 3: derivational and capability suffixes.
    if (word.len > 6) {
        if (std.mem.endsWith(u8, word, "ability") or std.mem.endsWith(u8, word, "ibility")) {
            word = word[0 .. word.len - 7];
        } else if (std.mem.endsWith(u8, word, "ation") or std.mem.endsWith(u8, word, "ition")) {
            word = word[0 .. word.len - 5];
        } else if (std.mem.endsWith(u8, word, "ction") or std.mem.endsWith(u8, word, "stion")) {
            word = word[0 .. word.len - 3];
        } else if (std.mem.endsWith(u8, word, "tion") or std.mem.endsWith(u8, word, "sion")) {
            word = word[0 .. word.len - 2];
        } else if (std.mem.endsWith(u8, word, "ment") or std.mem.endsWith(u8, word, "ness")) {
            word = word[0 .. word.len - 4];
        } else if (std.mem.endsWith(u8, word, "able") or std.mem.endsWith(u8, word, "ible")) {
            word = word[0 .. word.len - 4];
        } else if (std.mem.endsWith(u8, word, "ance") or std.mem.endsWith(u8, word, "ence")) {
            word = word[0 .. word.len - 4];
        } else if (std.mem.endsWith(u8, word, "ity") or std.mem.endsWith(u8, word, "ous")) {
            word = word[0 .. word.len - 3];
        } else if (std.mem.endsWith(u8, word, "ful") or std.mem.endsWith(u8, word, "ive")) {
            word = word[0 .. word.len - 3];
        } else if (std.mem.endsWith(u8, word, "ize") or std.mem.endsWith(u8, word, "ise")) {
            word = word[0 .. word.len - 3];
        } else if (std.mem.endsWith(u8, word, "ify") or std.mem.endsWith(u8, word, "ied")) {
            word = word[0 .. word.len - 3];
        } else if (std.mem.endsWith(u8, word, "ly") and word.len > 5) {
            word = word[0 .. word.len - 2];
        }
    }

    if (roots_map.get(word)) |root| return root;
    return if (word.len >= 3) word else token;
}

/// `word.slice(0, -n) + c`.
fn replaceTail(arena: Allocator, word: []const u8, n: usize, c: u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, word.len - n + 1);
    @memcpy(out[0 .. word.len - n], word[0 .. word.len - n]);
    out[word.len - n] = c;
    return out;
}

/// `tokenizeContent` (`dedup.ts:418-420`): the surface tokens, stemmed.
pub fn tokenizeContent(arena: Allocator, content: []const u8) Allocator.Error![]const []const u8 {
    const surface = try tokenizeSurfaceContent(arena, content);
    const out = try arena.alloc([]const u8, surface.len);
    for (surface, 0..) |token, i| out[i] = try stemToken(arena, token);
    return out;
}

// ---------------------------------------------------------------------------
// SimHash, Sørensen-Dice, Levenshtein and the bigram Jaccard.
// ---------------------------------------------------------------------------

/// `computeSimHash64` (`dedup.ts:426-453`): the 64-bit FNV-1a fingerprint of a
/// token list, every bit the majority vote of the tokens' hashes.
pub fn computeSimHash64(tokens: []const []const u8) u64 {
    if (tokens.len == 0) return 0;
    var votes: [64]i32 = @splat(0);
    const prime: u64 = 0x100000001b3;
    for (tokens) |token| {
        var h: u64 = 0xcbf29ce484222325;
        for (token) |c| {
            h ^= c;
            h *%= prime;
        }
        for (0..64) |bit| {
            votes[bit] += if ((h >> @intCast(bit)) & 1 == 1) 1 else -1;
        }
    }
    var fingerprint: u64 = 0;
    for (0..64) |bit| {
        if (votes[bit] > 0) fingerprint |= @as(u64, 1) << @intCast(bit);
    }
    return fingerprint;
}

/// `simHashHammingDistance` (`dedup.ts:456-464`).
pub fn simHashHammingDistance(a: u64, b: u64) u32 {
    return @popCount(a ^ b);
}

/// `sorensenDiceSets` (`dedup.ts:553-558`) over two sorted, duplicate-free id
/// lists.
fn diceSorted(a: []const u32, b: []const u32) f64 {
    if (a.len == 0 or b.len == 0) return 0;
    var inter: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (a[i] == b[j]) {
            inter += 1;
            i += 1;
            j += 1;
        } else if (a[i] < b[j]) {
            i += 1;
        } else {
            j += 1;
        }
    }
    return @as(f64, @floatFromInt(2 * inter)) / @as(f64, @floatFromInt(a.len + b.len));
}

/// The tokens of a text as an id set: ordered the way a JavaScript `Set` would
/// iterate them, and sorted for the intersection.
const TokenSet = struct {
    ordered: []const u32,
    sorted: []const u32,

    fn size(self: TokenSet) usize {
        return self.ordered.len;
    }
};

/// `sorensenDiceTokenSimilarity` (`dedup.ts:548-550`): the Dice coefficient of
/// two texts over their stemmed token sets.
pub fn sorensenDiceTokenSimilarity(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error!f64 {
    var interner: Interner = .{};
    const sa = try interner.set(arena, try tokenizeContent(arena, a));
    const sb = try interner.set(arena, try tokenizeContent(arena, b));
    return diceSorted(sa.sorted, sb.sorted);
}

/// Token strings to dense ids, so the sets compare as integers.
const Interner = struct {
    map: std.StringArrayHashMapUnmanaged(u32) = .empty,

    fn id(self: *Interner, arena: Allocator, token: []const u8) Allocator.Error!u32 {
        const entry = try self.map.getOrPut(arena, token);
        if (!entry.found_existing) entry.value_ptr.* = @intCast(self.map.count() - 1);
        return entry.value_ptr.*;
    }

    fn set(self: *Interner, arena: Allocator, tokens: []const []const u8) Allocator.Error!TokenSet {
        var seen: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        for (tokens) |token| try seen.put(arena, try self.id(arena, token), {});
        const ordered = try arena.dupe(u32, seen.keys());
        const sorted = try arena.dupe(u32, seen.keys());
        std.mem.sort(u32, sorted, {}, std.sort.asc(u32));
        return .{ .ordered = ordered, .sorted = sorted };
    }
};

/// `levenshteinSimilarity` (`dedup.ts:505-524`). The two rows are scratch
/// buffers of at least `b.len + 1` entries.
fn levenshteinSimilarity(a: []const u8, b: []const u8, row_a: []usize, row_b: []usize) f64 {
    if (std.mem.eql(u8, a, b)) return 1;
    if (a.len == 0 or b.len == 0) return 0;
    var prev = row_a[0 .. b.len + 1];
    var cur = row_b[0 .. b.len + 1];
    for (0..b.len + 1) |j| prev[j] = j;
    for (1..a.len + 1) |i| {
        cur[0] = i;
        const ca = a[i - 1];
        for (1..b.len + 1) |j| {
            const cost: usize = if (ca == b[j - 1]) 0 else 1;
            cur[j] = @min(@min(prev[j] + 1, cur[j - 1] + 1), prev[j - 1] + cost);
        }
        const tmp = prev;
        prev = cur;
        cur = tmp;
    }
    return 1.0 - @as(f64, @floatFromInt(prev[b.len])) / @as(f64, @floatFromInt(@max(a.len, b.len)));
}

/// The sorted bigram keys of a normalized string (`dedup.ts:527-533`).
fn bigramKeys(arena: Allocator, s: []const u8) Allocator.Error![]const u16 {
    var keys: std.ArrayList(u16) = .empty;
    if (s.len >= 2) {
        for (0..s.len - 1) |i| try keys.append(arena, @as(u16, s[i]) << 8 | s[i + 1]);
    }
    std.mem.sort(u16, keys.items, {}, std.sort.asc(u16));
    var unique: usize = 0;
    for (keys.items, 0..) |key, i| {
        if (i == 0 or key != keys.items[i - 1]) {
            keys.items[unique] = key;
            unique += 1;
        }
    }
    return keys.items[0..unique];
}

/// `bigramJaccard` (`dedup.ts:526-541`). Two strings without a bigram give
/// `0/0`: NaN, which compares false, exactly as in the package.
fn bigramJaccard(a: []const u16, b: []const u16) f64 {
    var inter: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (a[i] == b[j]) {
            inter += 1;
            i += 1;
            j += 1;
        } else if (a[i] < b[j]) {
            i += 1;
        } else {
            j += 1;
        }
    }
    return @as(f64, @floatFromInt(inter)) / @as(f64, @floatFromInt(a.len + b.len - inter));
}

// ---------------------------------------------------------------------------
// Time: the dates the package parses with `Date.parse`.
// ---------------------------------------------------------------------------

/// The local zone a zoneless timestamp is read in. The observer stamps
/// observations `YYYY-MM-DD HH:MM` in local time and V8 reads such a string
/// in the local zone, so the age of an observation depends on it.
pub const Zone = struct {
    /// Minutes east of UTC when there is no resolver.
    fixed_minutes: i32 = 0,
    /// The platform's offset, in milliseconds east of UTC, for a wall-clock
    /// instant read as if it were UTC. Handles daylight saving per date.
    resolver: ?*const fn (wall_ms: i64) i64 = null,

    fn offsetMs(self: Zone, wall_ms: i64) i64 {
        if (self.resolver) |resolve| return resolve(wall_ms);
        return @as(i64, self.fixed_minutes) * 60_000;
    }
};

fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = year_in - (if (month <= 2) @as(i64, 1) else 0);
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Cursor = struct {
    s: []const u8,
    i: usize = 0,

    fn peek(self: *const Cursor) ?u8 {
        return if (self.i < self.s.len) self.s[self.i] else null;
    }

    /// Between `min` and `max` digits, as a number; null when fewer than `min`.
    fn digits(self: *Cursor, min: usize, max: usize) ?i64 {
        var n: usize = 0;
        var v: i64 = 0;
        while (n < max and self.i < self.s.len and self.s[self.i] >= '0' and self.s[self.i] <= '9') : (n += 1) {
            v = v * 10 + (self.s[self.i] - '0');
            self.i += 1;
        }
        return if (n >= min) v else null;
    }

    fn eat(self: *Cursor, c: u8) bool {
        if (self.peek() == c) {
            self.i += 1;
            return true;
        }
        return false;
    }
};

/// `Date.parse` for the forms the package's corpus holds: ISO 8601 (`YYYY`,
/// `YYYY-MM`, `YYYY-MM-DD`, with `THH:MM[:SS[.fff]]` and `Z` or `±HH:MM`) and
/// the observer's `YYYY-MM-DD HH:MM[:SS]`, which V8 reads in the local zone
/// (a date alone is UTC). Anything else is NaN (null here): a free-form date
/// such as `May 11, 2026` is outside this port.
pub fn parseDateMs(text: []const u8, zone: Zone) ?i64 {
    var c: Cursor = .{ .s = text };
    const year = c.digits(4, 4) orelse return null;
    var month: i64 = 1;
    var day: i64 = 1;
    if (c.eat('-')) {
        month = c.digits(2, 2) orelse return null;
        if (c.eat('-')) day = c.digits(2, 2) orelse return null;
    }
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;

    var hour: i64 = 0;
    var minute: i64 = 0;
    var second: i64 = 0;
    var millis: i64 = 0;
    var has_time = false;
    var zone_ms: ?i64 = null;
    var legacy = false;
    var iso_t = false;

    if (c.peek()) |sep| {
        if (sep == 'T' or sep == 't') {
            iso_t = true;
            c.i += 1;
        } else if (sep == ' ') {
            legacy = true;
            while (c.eat(' ')) {}
        } else return null;
        if (iso_t and c.i >= c.s.len) return null;
        if (c.i < c.s.len) {
            has_time = true;
            hour = c.digits(if (iso_t) 2 else 1, 2) orelse return null;
            if (!c.eat(':')) return null;
            minute = c.digits(if (iso_t) 2 else 1, 2) orelse return null;
            if (c.eat(':')) {
                second = c.digits(if (iso_t) 2 else 1, 2) orelse return null;
                if (c.eat('.')) {
                    var n: usize = 0;
                    var v: i64 = 0;
                    while (c.peek()) |d| {
                        if (d < '0' or d > '9') break;
                        if (n < 3) v = v * 10 + (d - '0');
                        n += 1;
                        c.i += 1;
                    }
                    if (n == 0) return null;
                    while (n < 3) : (n += 1) v *= 10;
                    millis = v;
                }
            }
            if (legacy) while (c.eat(' ')) {};
            if (c.peek()) |z| {
                if (z == 'Z' or z == 'z') {
                    c.i += 1;
                    zone_ms = 0;
                } else if (z == '+' or z == '-') {
                    c.i += 1;
                    const hh = c.digits(2, 2) orelse return null;
                    _ = c.eat(':');
                    const mm = c.digits(2, 2) orelse return null;
                    if (hh > 23 or mm > 59) return null;
                    const total = (hh * 60 + mm) * 60_000;
                    zone_ms = if (z == '+') total else -total;
                }
            }
            if (legacy) while (c.eat(' ')) {};
            if (c.i != c.s.len) return null;
        }
    }
    if (hour > 24 or minute > 59 or second > 59) return null;
    if (hour == 24 and (minute != 0 or second != 0 or millis != 0)) return null;

    const wall = (daysFromCivil(year, month, day) * 86_400_000) + hour * 3_600_000 + minute * 60_000 + second * 1000 + millis;
    if (zone_ms) |offset| return wall - offset;
    // A date alone is UTC; a time, or a space after the date, makes it local.
    if (!has_time and !legacy) return wall;
    return wall - zone.offsetMs(wall);
}

/// `relativeTime` (`format-export.ts:73-90`): the age of a timestamp.
pub fn relativeTime(arena: Allocator, timestamp: ?[]const u8, now_ms: i64, zone: Zone) Allocator.Error!?[]const u8 {
    const text = timestamp orelse return null;
    if (text.len == 0) return null;
    const t = parseDateMs(text, zone) orelse return null;
    const diff: i64 = @max(0, now_ms - t);
    const minutes = @divFloor(diff, 60_000);
    if (minutes < 1) return "just now";
    if (minutes < 60) return try std.fmt.allocPrint(arena, "{d}m ago", .{minutes});
    const hours = @divFloor(minutes, 60);
    if (hours < 24) return try std.fmt.allocPrint(arena, "{d}h ago", .{hours});
    const days = @divFloor(hours, 24);
    if (days < 14) return try std.fmt.allocPrint(arena, "{d}d ago", .{days});
    const weeks = @divFloor(days, 7);
    if (days < 60) return try std.fmt.allocPrint(arena, "{d}w ago", .{weeks});
    const months = @divFloor(days, 30);
    if (months < 24) return try std.fmt.allocPrint(arena, "{d}mo ago", .{months});
    return try std.fmt.allocPrint(arena, "{d}y ago", .{@divFloor(days, 365)});
}

// ---------------------------------------------------------------------------
// localeCompare.
// ---------------------------------------------------------------------------

/// ICU's root collation weights for ASCII (the primary level; letters share a
/// weight across case; 0 is completely ignorable). Read off `Intl.Collator`.
const primary_weight = [128]u8{
    0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    6, 12, 16, 28, 38, 29, 27, 15, 17, 18, 24, 32, 9, 8, 14, 25,
    39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 11, 10, 33, 34, 35, 13,
    23, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
    64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 19, 26, 20, 31, 7,
    30, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
    64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 21, 36, 22, 37, 0,
};

/// A collation element: the primary weight, and whether the letter was upper
/// case (the tertiary level: lower case sorts first).
const Elem = struct { primary: u32, upper: bool };

fn nextElem(s: []const u8, i: *usize) ?Elem {
    while (i.* < s.len) {
        const d = decode(s, i.*);
        i.* += d.len;
        if (d.cp < 0x80) {
            const w = primary_weight[d.cp];
            if (w == 0) continue;
            return .{ .primary = w, .upper = d.cp >= 'A' and d.cp <= 'Z' };
        }
        // Outside ASCII the port orders by code point after every ASCII letter.
        return .{ .primary = 1000 + @as(u32, d.cp), .upper = false };
    }
    return null;
}

/// `a.localeCompare(b)` in ICU's root collation, for ASCII text: the primary
/// weights decide, then a lower-case letter sorts before its upper-case twin.
/// Non-ASCII code points compare by code point after the ASCII letters.
pub fn compareCollation(a: []const u8, b: []const u8) i32 {
    var ia: usize = 0;
    var ib: usize = 0;
    while (true) {
        const ea = nextElem(a, &ia);
        const eb = nextElem(b, &ib);
        if (ea == null and eb == null) break;
        if (ea == null) return -1;
        if (eb == null) return 1;
        if (ea.?.primary != eb.?.primary) return if (ea.?.primary < eb.?.primary) -1 else 1;
    }
    ia = 0;
    ib = 0;
    while (true) {
        const ea = nextElem(a, &ia) orelse break;
        const eb = nextElem(b, &ib) orelse break;
        if (ea.upper != eb.upper) return if (!ea.upper) -1 else 1;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// The corpus.
// ---------------------------------------------------------------------------

/// `MemorySource` (`src/project-recall/corpus.ts:44`).
pub const Source = enum { branch, pending, orphan };

/// An observation or a reflection of the corpus (`corpus.ts:46-63`).
pub const Item = struct {
    /// The observation memory id; reflections have none (`corpus.ts:48`).
    id: ?[]const u8 = null,
    content: []const u8,
    /// A reflection has no tier of its own; its tier is inferred from the
    /// observations it cites.
    relevance: Relevance = .medium,
    timestamp: ?[]const u8 = null,
    session_id: []const u8 = "",
    /// The observation ids a reflection cites (`corpus.ts:64`).
    supporting_observation_ids: []const []const u8 = &.{},
    source: Source = .branch,
};

/// `ProjectCorpus` (`corpus.ts:65-78`).
pub const Corpus = struct {
    observations: []const Item = &.{},
    reflections: []const Item = &.{},
    sessions_considered: usize = 0,
    files_with_markers: usize = 0,
    /// The dropper-pruned ids; duplicates count once (a `Set`).
    dropped_ids: []const []const u8 = &.{},
    orphaned_sessions: usize = 0,
};

/// `ExportStats` (`format-export.ts:248-263`).
pub const Stats = struct {
    sessions_considered: usize = 0,
    files_with_markers: usize = 0,
    observations_total: usize = 0,
    observations_clustered: usize = 0,
    observations_rendered: usize = 0,
    observations_filtered: usize = 0,
    suppressed_by_reflections: usize = 0,
    duplicates_collapsed: usize = 0,
    reflections_total: usize = 0,
    dropped_excluded: usize = 0,
    orphaned_observations: usize = 0,
    orphaned_reflections: usize = 0,
    orphaned_sessions: usize = 0,
    topic_groups: usize = 0,
};

pub const Options = struct {
    now_ms: i64,
    title: []const u8,
    zone: Zone = .{},
};

pub const Result = struct {
    markdown: []u8,
    stats: Stats,
};

// ---------------------------------------------------------------------------
// The density of technical artifacts.
// ---------------------------------------------------------------------------

/// The five patterns of `technicalDensityFactor` (`format-export.ts:118-163`),
/// compiled once. Their sources are the package's, character for character.
pub const Density = struct {
    file: regex.Pattern,
    symbol: regex.Pattern,
    api: regex.Pattern,
    config: regex.Pattern,
    system: regex.Pattern,

    const file_exts =
        "ts|tsx|js|jsx|mjs|cjs|vue|svelte|astro|html|css|scss|sass|less|wasm|" ++
        "rs|go|c|cpp|cc|cxx|h|hpp|zig|nim|java|kt|kts|scala|cs|fs|swift|" ++
        "py|rb|php|lua|pl|sh|bash|zsh|fish|" ++
        "json|json5|jsonc|yaml|yml|toml|xml|ini|env|sql|prisma|graphql|gql|proto|tf|hcl";

    pub fn init(gpa: Allocator) regex.Error!Density {
        const file_pattern =
            "\\b[\\w.-]+[\\\\/][\\w.-]+(?:\\.(?:" ++ file_exts ++ "))?\\b|" ++
            "\\b[\\w.-]+\\.(?:" ++ file_exts ++ ")\\b|" ++
            "\\b(?:Dockerfile|Containerfile|Makefile|Vagrantfile|Procfile|package\\.json|Cargo\\.toml|go\\.mod|requirements\\.txt|pyproject\\.toml|pom\\.xml|build\\.gradle|\\.gitignore|\\.dockerignore|\\.env(?:\\.[\\w-]+)?)\\b";
        const symbol_pattern =
            "\\b[a-zA-Z_]\\w*\\(\\)|\\b[a-zA-Z_]\\w*(?:::|->|\\.)[a-zA-Z_]\\w*|\\b[a-z]+[A-Z]\\w*\\b|\\b[A-Z][a-z]+[A-Z]\\w*\\b|" ++
            "\\b(?:Array|Option|Result|Map|Set|Promise|Vec|List|HashMap)<[\\w\\s,<>]+>|@\\w+(?:\\([^)]*\\))?|#\\[\\w+(?:\\([^)]*\\))?\\]";
        const api_pattern =
            "\\b(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\\s+\\/[/\\w:.-]*|" ++
            "\\b[1-5]\\d{2}\\s+(?:OK|Created|Accepted|No Content|Bad Request|Unauthorized|Forbidden|Not Found|Conflict|Too Many Requests|Internal Server Error|Bad Gateway|Service Unavailable)\\b|" ++
            "\\/(?:api|v[0-9]+|auth|users|healthz|metrics|ws|graphql)[/\\w:.-]*";
        const config_pattern =
            "\\b(?:REACT_APP_|NEXT_PUBLIC_|VITE_|DATABASE_|NODE_|AWS_|DOCKER_|KUBE_|PI_|PI_BLACKHOLE_)[A-Z0-9_]+\\b|" ++
            "\\b[A-Z][A-Z0-9_]{3,}\\b|" ++
            "\\b(?:--[a-z0-9_-]+(?:=[^\\s]+)?|-[a-zA-Z]{1,3})\\b|" ++
            "\\b(?:npm|pnpm|yarn|bun|cargo|go|rustc|docker|kubectl|git|make|pytest|pip|uv)\\s+[a-z0-9_-]+";
        const system_pattern =
            "\\b[A-Z]\\w*(?:Exception|Error|Fault|Failure|Panic|SIGSEGV|SIGTERM|ECONNREFUSED|ETIMEDOUT|ENOTFOUND)\\b|" ++
            "\\b[a-f0-9]{7,40}\\b|\\bv?\\d+\\.\\d+\\.\\d+(?:-[a-zA-Z0-9_.-]+)?\\b";
        var file = try regex.compile(gpa, file_pattern, true);
        errdefer file.deinit();
        var symbol = try regex.compile(gpa, symbol_pattern, false);
        errdefer symbol.deinit();
        var api = try regex.compile(gpa, api_pattern, true);
        errdefer api.deinit();
        var config = try regex.compile(gpa, config_pattern, false);
        errdefer config.deinit();
        const system = try regex.compile(gpa, system_pattern, true);
        return .{ .file = file, .symbol = symbol, .api = api, .config = config, .system = system };
    }

    pub fn deinit(self: *Density) void {
        self.file.deinit();
        self.symbol.deinit();
        self.api.deinit();
        self.config.deinit();
        self.system.deinit();
    }

    /// `technicalDensityFactor` (`format-export.ts:118-163`): 1.0 for prose,
    /// rising sublinearly with the file paths, code symbols, routes, config
    /// keys and error classes the text names.
    pub fn factor(self: *const Density, arena: Allocator, content: []const u8) Allocator.Error!f64 {
        const text = try asciiSpaces(arena, content);
        var entity_count: f64 = 0;
        entity_count += @as(f64, @floatFromInt(self.file.count(text))) * 1.5;
        entity_count += @as(f64, @floatFromInt(self.symbol.count(text)));
        entity_count += @as(f64, @floatFromInt(self.api.count(text))) * 1.5;
        entity_count += @as(f64, @floatFromInt(self.config.count(text))) * 1.5;
        entity_count += @as(f64, @floatFromInt(self.system.count(text)));
        return 1.0 + 0.12 * @log2(1.0 + entity_count);
    }
};

/// The text with every non-ASCII JavaScript space (NBSP, the Unicode spaces,
/// the line and paragraph separators, the BOM) turned into an ASCII space, so
/// the byte-oriented engine's `\s` agrees with JavaScript's.
fn asciiSpaces(arena: Allocator, content: []const u8) Allocator.Error![]const u8 {
    var ascii = true;
    for (content) |c| if (c >= 0x80) {
        ascii = false;
        break;
    };
    if (ascii) return content;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < content.len) {
        const d = decode(content, i);
        if (d.cp >= 0x80 and isJsSpace(d.cp)) {
            try out.append(arena, ' ');
        } else {
            try out.appendSlice(arena, content[i .. i + d.len]);
        }
        i += d.len;
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// The engine: one export's working state.
// ---------------------------------------------------------------------------

const UnionFind = struct {
    parent: []usize,

    fn init(arena: Allocator, n: usize) Allocator.Error!UnionFind {
        const parent = try arena.alloc(usize, n);
        for (parent, 0..) |*slot, i| slot.* = i;
        return .{ .parent = parent };
    }

    fn find(self: *UnionFind, start: usize) usize {
        var x = start;
        while (self.parent[x] != x) {
            self.parent[x] = self.parent[self.parent[x]];
            x = self.parent[x];
        }
        return x;
    }

    /// `union(a, b)` (`dedup.ts:620-622`): the root of `a` hangs under the root
    /// of `b`.
    fn merge(self: *UnionFind, a: usize, b: usize) void {
        const ra = self.find(a);
        const rb = self.find(b);
        self.parent[ra] = rb;
    }
};

/// An item with the values the clustering reads again and again.
const Rec = struct {
    item: Item,
    /// `normalizeContent(content)`.
    norm: []const u8,
    /// `Date.parse(timestamp)`, or null when absent or unparsable (`tsValue`).
    ts: ?i64,
    bigrams: []const u16,
};

const Group = struct {
    key: []const u8,
    members: std.ArrayList(usize),
};

/// `MemoryCluster` (`dedup.ts:567-590`).
const Cluster = struct {
    /// Index of the representative in the cluster's `Rec` list.
    rep: usize,
    occurrences: usize,
    distinct_sessions: usize,
    best_relevance: Relevance,
    max_related_similarity: f64,
    /// Every non-empty member id (uncapped).
    all_ids: []const []const u8,
    hidden_variants: usize,
};

const Engine = struct {
    gpa: Allocator,
    arena: Allocator,
    interner: Interner = .{},
    density: Density,
    zone: Zone,
    now_ms: i64,
    row_a: []usize,
    row_b: []usize,

    fn tokenSet(self: *Engine, text: []const u8) Allocator.Error!TokenSet {
        return self.interner.set(self.arena, try tokenizeContent(self.arena, text));
    }

    fn rec(self: *Engine, item: Item) Allocator.Error!Rec {
        const norm = try normalizeContent(self.arena, item.content);
        return .{
            .item = item,
            .norm = norm,
            .ts = if (item.timestamp) |t| (if (t.len == 0) null else parseDateMs(t, self.zone)) else null,
            .bigrams = try bigramKeys(self.arena, norm),
        };
    }

    fn recs(self: *Engine, items: []const Item) Allocator.Error![]Rec {
        const out = try self.arena.alloc(Rec, items.len);
        for (items, 0..) |item, i| out[i] = try self.rec(item);
        return out;
    }

    fn lev(self: *Engine, a: []const u8, b: []const u8) f64 {
        return levenshteinSimilarity(a, b, self.row_a, self.row_b);
    }
};

/// `tsValue` (`dedup.ts:598-602`).
fn tsValue(r: Rec) i64 {
    return r.ts orelse 0;
}

/// `pickRep` (`dedup.ts:604-606`): the newest member, the first on a tie.
fn pickRep(recs: []const Rec, members: []const usize) usize {
    var best = members[0];
    for (members[1..]) |m| {
        if (tsValue(recs[m]) > tsValue(recs[best])) best = m;
    }
    return best;
}

fn groupByNormalizedContent(e: *Engine, recs: []const Rec) Allocator.Error![]Group {
    var index: std.StringArrayHashMapUnmanaged(usize) = .empty;
    var groups: std.ArrayList(Group) = .empty;
    for (recs, 0..) |r, i| {
        const entry = try index.getOrPut(e.arena, r.norm);
        if (entry.found_existing) {
            try groups.items[entry.value_ptr.*].members.append(e.arena, i);
        } else {
            entry.value_ptr.* = groups.items.len;
            var members: std.ArrayList(usize) = .empty;
            try members.append(e.arena, i);
            try groups.append(e.arena, .{ .key = r.norm, .members = members });
        }
    }
    return groups.items;
}

/// `collectMergedGroups` (`dedup.ts:642-657`): the groups of the union-find in
/// the order of their first member; a merged group keeps its first key.
fn collectMergedGroups(e: *Engine, groups: []const Group, uf: *UnionFind) Allocator.Error![]Group {
    var order: std.AutoArrayHashMapUnmanaged(usize, usize) = .empty;
    var merged: std.ArrayList(Group) = .empty;
    for (groups, 0..) |g, i| {
        const root = uf.find(i);
        const entry = try order.getOrPut(e.arena, root);
        if (entry.found_existing) {
            try merged.items[entry.value_ptr.*].members.appendSlice(e.arena, g.members.items);
        } else {
            entry.value_ptr.* = merged.items.len;
            var members: std.ArrayList(usize) = .empty;
            try members.appendSlice(e.arena, g.members.items);
            try merged.append(e.arena, .{ .key = g.key, .members = members });
        }
    }
    return merged.items;
}

/// `fuzzyMergeGroups` (`dedup.ts:663-688`): bigram-Jaccard prefilter, then
/// Levenshtein at 0.88 with a drift guard against the root's key.
fn fuzzyMergeGroups(e: *Engine, recs: []const Rec, groups: []Group) Allocator.Error![]Group {
    var uf = try UnionFind.init(e.arena, groups.len);
    // The group's bigrams: those of its first member's key.
    const bigrams = try e.arena.alloc([]const u16, groups.len);
    for (groups, 0..) |g, i| bigrams[i] = recs[g.members.items[0]].bigrams;
    for (0..groups.len) |i| {
        for (i + 1..groups.len) |j| {
            const root_i = uf.find(i);
            const root_j = uf.find(j);
            if (root_i == root_j) continue;
            const a = groups[i].key;
            const b = groups[j].key;
            if (lengthsDiffer(a.len, b.len, fuzzy_threshold)) continue;
            if (bigramJaccard(bigrams[i], bigrams[j]) < fuzzy_threshold - 0.15) continue;
            if (e.lev(a, b) >= fuzzy_threshold) {
                const root_key = groups[root_i].key;
                if (e.lev(root_key, b) >= fuzzy_threshold - 0.08) uf.merge(i, j);
            }
        }
    }
    return collectMergedGroups(e, groups, &uf);
}

/// `Math.abs(la - lb) > (1 - threshold) * Math.max(la, lb, 1)`.
fn lengthsDiffer(la: usize, lb: usize, threshold: f64) bool {
    const delta: f64 = @floatFromInt(if (la > lb) la - lb else lb - la);
    const longest: f64 = @floatFromInt(@max(@max(la, lb), 1));
    return delta > (1.0 - threshold) * longest;
}

/// `sorensenMergeGroups` (`dedup.ts:696-734`): SimHash prefilter, a Levenshtein
/// floor of 0.45, then Dice at 0.70, with a drift guard against the root's
/// token set.
fn sorensenMergeGroups(e: *Engine, recs: []const Rec, groups: []Group) Allocator.Error![]Group {
    var uf = try UnionFind.init(e.arena, groups.len);
    const reps = try e.arena.alloc([]const u8, groups.len);
    const sets = try e.arena.alloc(TokenSet, groups.len);
    const hashes = try e.arena.alloc(u64, groups.len);
    for (groups, 0..) |g, i| {
        reps[i] = recs[pickRep(recs, g.members.items)].norm;
        const tokens = try tokenizeContent(e.arena, reps[i]);
        sets[i] = try e.interner.set(e.arena, tokens);
        hashes[i] = computeSimHash64(tokens);
    }
    for (0..groups.len) |i| {
        for (i + 1..groups.len) |j| {
            const root_i = uf.find(i);
            const root_j = uf.find(j);
            if (root_i == root_j) continue;
            const a = reps[i];
            const b = reps[j];
            if (lengthsDiffer(a.len, b.len, sorensen_fuzzy_threshold)) continue;
            if (sets[i].size() >= 4 and sets[j].size() >= 4 and
                simHashHammingDistance(hashes[i], hashes[j]) > sorensen_simhash_prune) continue;
            if (e.lev(a, b) < sorensen_min_levenshtein) continue;
            if (diceSorted(sets[i].sorted, sets[j].sorted) >= sorensen_fuzzy_threshold) {
                if (diceSorted(sets[root_i].sorted, sets[j].sorted) >= sorensen_fuzzy_threshold - 0.1) uf.merge(i, j);
            }
        }
    }
    return collectMergedGroups(e, groups, &uf);
}

const ClusterOptions = struct {
    fuzzy: bool = false,
    sorensen: bool = false,
    /// Observations rank their representative among the members of the best
    /// tier; reflections are all "medium" and carry no ids.
    observations: bool,
};

/// `clusterObservations` / `clusterReflections` (`dedup.ts:794-838`) and
/// `finalizeClusters` (`dedup.ts:736-784`).
fn clusterItems(e: *Engine, recs: []const Rec, opts: ClusterOptions) Allocator.Error![]Cluster {
    var groups = try groupByNormalizedContent(e, recs);
    if (opts.fuzzy and groups.len > 1) groups = try fuzzyMergeGroups(e, recs, groups);
    if (opts.sorensen and groups.len > 1) groups = try sorensenMergeGroups(e, recs, groups);

    var clusters: std.ArrayList(Cluster) = .empty;
    for (groups) |g| {
        const members = g.members.items;
        var best: Relevance = .medium;
        var rep: usize = undefined;
        if (opts.observations) {
            best = .low;
            for (members) |m| {
                if (tierWeight(recs[m].item.relevance) > tierWeight(best)) best = recs[m].item.relevance;
            }
            var tiered: std.ArrayList(usize) = .empty;
            for (members) |m| {
                if (recs[m].item.relevance == best) try tiered.append(e.arena, m);
            }
            rep = pickRep(recs, if (tiered.items.len > 0) tiered.items else members);
        } else {
            rep = pickRep(recs, members);
        }
        const rep_key = recs[rep].norm;
        var variants: usize = 0;
        for (members) |m| {
            if (m != rep and !std.mem.eql(u8, recs[m].norm, rep_key)) variants += 1;
        }
        var ids: std.ArrayList([]const u8) = .empty;
        if (opts.observations) {
            for (members) |m| {
                if (recs[m].item.id) |id| {
                    if (id.len > 0) try ids.append(e.arena, id);
                }
            }
        }
        var sessions: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (members) |m| try sessions.put(e.arena, recs[m].item.session_id, {});
        try clusters.append(e.arena, .{
            .rep = rep,
            .occurrences = members.len,
            .distinct_sessions = sessions.count(),
            .best_relevance = best,
            .max_related_similarity = 0,
            .all_ids = ids.items,
            .hidden_variants = variants,
        });
    }

    // Consensus rerank signal: the largest Dice to any other cluster's rep.
    if (opts.observations and clusters.items.len > 1) {
        const sets = try e.arena.alloc(TokenSet, clusters.items.len);
        for (clusters.items, 0..) |c, i| sets[i] = try e.tokenSet(recs[c.rep].item.content);
        for (clusters.items, 0..) |*c, i| {
            var max_sim: f64 = 0;
            for (sets, 0..) |other, j| {
                if (i == j) continue;
                const sim = diceSorted(sets[i].sorted, other.sorted);
                if (sim > max_sim) max_sim = sim;
            }
            c.max_related_similarity = max_sim;
        }
    }
    return clusters.items;
}

// ---------------------------------------------------------------------------
// Scoring.
// ---------------------------------------------------------------------------

/// `recencyDecay` (`format-export.ts:92-99`): `1/(1+days)^exp`.
pub fn recencyDecay(ts: ?i64, now_ms: i64, tier: Relevance) f64 {
    const t = ts orelse return 0.5;
    const diff: f64 = @floatFromInt(now_ms - t);
    const days = @max(0.0, diff / 86_400_000.0);
    return 1.0 / std.math.pow(f64, 1.0 + days, tierDecayExp(tier));
}

/// `burstPenalty` (`format-export.ts:106-111`).
pub fn burstPenalty(occurrences: usize, distinct_sessions: usize) f64 {
    if (distinct_sessions == 0) return 1;
    const ratio = @as(f64, @floatFromInt(occurrences)) / @as(f64, @floatFromInt(distinct_sessions));
    if (ratio <= 1.5) return 1;
    return 1.0 / (1.0 + burst_penalty_weight * @log2(ratio));
}

fn lengthAndDensityFactor(e: *Engine, content: []const u8) Allocator.Error!f64 {
    const tokens = (try tokenizeContent(e.arena, content)).len;
    const len_factor = 1.0 + length_weight * @log2(1.0 + @as(f64, @floatFromInt(tokens)) / 8.0);
    const tech_factor = try e.density.factor(e.arena, content);
    return len_factor * tech_factor;
}

fn clusterScore(e: *Engine, recs: []const Rec, c: Cluster, tier: Relevance, coverage: usize) Allocator.Error!f64 {
    const r = recs[c.rep];
    return tierWeight(tier) *
        recencyDecay(r.ts, e.now_ms, tier) *
        (1.0 + @log2(1.0 + @as(f64, @floatFromInt(c.distinct_sessions)))) *
        (1.0 + coverage_weight * @log2(1.0 + @as(f64, @floatFromInt(coverage)))) *
        (1.0 + consensus_weight * c.max_related_similarity) *
        burstPenalty(c.occurrences, c.distinct_sessions) *
        try lengthAndDensityFactor(e, r.item.content);
}

const TierMap = std.StringArrayHashMapUnmanaged(Relevance);

/// `buildObsTierMap` (`format-export.ts:189-195`): the last record of an id wins.
fn buildObsTierMap(arena: Allocator, observations: []const Rec) Allocator.Error!TierMap {
    var map: TierMap = .empty;
    for (observations) |o| {
        if (o.item.id) |id| {
            if (id.len > 0) try map.put(arena, id, o.item.relevance);
        }
    }
    return map;
}

/// `inferReflectionTier` (`format-export.ts:202-219`): the highest tier among
/// the cited observations, "medium" when none resolves.
fn inferReflectionTier(r: Rec, obs_tier: *const TierMap) Relevance {
    if (r.item.supporting_observation_ids.len == 0) return .medium;
    var best: Relevance = .medium;
    var best_rank: f64 = 0;
    for (r.item.supporting_observation_ids) |id| {
        const rel = obs_tier.get(id) orelse continue;
        const rank = tierWeight(rel);
        if (rank > best_rank) {
            best_rank = rank;
            best = rel;
        }
    }
    return best;
}

/// `reflectionScore` (`format-export.ts:227-242`).
fn reflectionScore(e: *Engine, r: Rec, c: Cluster, obs_tier: *const TierMap) Allocator.Error!f64 {
    const tier = inferReflectionTier(r, obs_tier);
    return tierWeight(tier) *
        recencyDecay(r.ts, e.now_ms, tier) *
        (1.0 + @log2(1.0 + @as(f64, @floatFromInt(c.distinct_sessions)))) *
        (1.0 + @log2(1.0 + @as(f64, @floatFromInt(r.item.supporting_observation_ids.len)))) *
        burstPenalty(c.occurrences, c.distinct_sessions) *
        try lengthAndDensityFactor(e, r.item.content);
}

/// `buildCoverageIndex` (`format-export.ts:268-276`): reflections citing each id.
fn buildCoverageIndex(arena: Allocator, reflections: []const Rec) Allocator.Error!std.StringArrayHashMapUnmanaged(usize) {
    var index: std.StringArrayHashMapUnmanaged(usize) = .empty;
    for (reflections) |r| {
        for (r.item.supporting_observation_ids) |id| {
            const entry = try index.getOrPut(arena, id);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }
    return index;
}

/// `clusterCoverage` (`format-export.ts:279-296`).
fn clusterCoverage(arena: Allocator, c: Cluster, index: *const std.StringArrayHashMapUnmanaged(usize)) Allocator.Error!usize {
    var total: usize = 0;
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (c.all_ids) |id| {
        const entry = try seen.getOrPut(arena, id);
        if (entry.found_existing) continue;
        if (index.get(id)) |n| total += n;
    }
    return total;
}

/// `passesViability` (`format-export.ts:304-314`).
fn passesViability(arena: Allocator, recs: []const Rec, c: Cluster, coverage: usize) Allocator.Error!bool {
    if (c.distinct_sessions >= 2) return true;
    if (coverage > 0) return true;
    if (c.best_relevance == .low) return false;
    if (c.best_relevance == .medium) {
        return utf16Len(try flatten(arena, recs[c.rep].item.content)) >= 50;
    }
    return true;
}

/// `suppressCoveredByReflections` (`format-export.ts:336-382`): observation
/// clusters that restate a rendered reflection are dropped.
fn suppressCoveredByReflections(
    e: *Engine,
    obs: []const Rec,
    obs_clusters: []const Cluster,
    refl: []const Rec,
    refl_clusters: []const Cluster,
) Allocator.Error!struct { kept: []const Cluster, suppressed: usize } {
    if (obs_clusters.len == 0 or refl_clusters.len == 0) return .{ .kept = obs_clusters, .suppressed = 0 };
    var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
    const Sig = struct { set: TokenSet, hash: u64, length: usize };
    const sigs = try e.arena.alloc(Sig, refl_clusters.len);
    for (refl_clusters, 0..) |c, i| {
        const norm = try normalizeContent(e.arena, refl[c.rep].item.content);
        try keys.put(e.arena, norm, {});
        const tokens = try tokenizeContent(e.arena, norm);
        sigs[i] = .{ .set = try e.interner.set(e.arena, tokens), .hash = computeSimHash64(tokens), .length = norm.len };
    }
    var kept: std.ArrayList(Cluster) = .empty;
    var suppressed: usize = 0;
    for (obs_clusters) |c| {
        const norm = try normalizeContent(e.arena, obs[c.rep].item.content);
        if (keys.contains(norm)) {
            suppressed += 1;
            continue;
        }
        const tokens = try tokenizeContent(e.arena, norm);
        if (tokens.len < 4) {
            try kept.append(e.arena, c);
            continue;
        }
        const hash = computeSimHash64(tokens);
        const set = try e.interner.set(e.arena, tokens);
        var covered = false;
        for (sigs) |sig| {
            if (sig.set.size() < 4) continue;
            if (lengthsDiffer(norm.len, sig.length, suppress_sorensen_threshold)) continue;
            if (simHashHammingDistance(hash, sig.hash) > suppress_simhash_hamming) continue;
            if (diceSorted(set.sorted, sig.set.sorted) >= suppress_sorensen_threshold) {
                covered = true;
                break;
            }
        }
        if (covered) suppressed += 1 else try kept.append(e.arena, c);
    }
    return .{ .kept = kept.items, .suppressed = suppressed };
}

// ---------------------------------------------------------------------------
// Topics.
// ---------------------------------------------------------------------------

/// The tokens of one cluster's representative, as the topic graph reads them
/// (`topicTokenData`, `format-export.ts:415-421`): the stems minus the topic
/// stop words, and the surface forms at the same positions.
const TopicTokens = struct {
    ordered: []const []const u8,
    surface: []const []const u8,
    set: TokenSet,
};

fn topicTokens(e: *Engine, content: []const u8) Allocator.Error!TopicTokens {
    const surface = try tokenizeSurfaceContent(e.arena, try flatten(e.arena, content));
    var ordered: std.ArrayList([]const u8) = .empty;
    var kept_surface: std.ArrayList([]const u8) = .empty;
    for (surface) |s| {
        const stem = try stemToken(e.arena, s);
        if (topic_stop_set.has(stem)) continue;
        try ordered.append(e.arena, stem);
        try kept_surface.append(e.arena, s);
    }
    return .{
        .ordered = ordered.items,
        .surface = kept_surface.items,
        .set = try e.interner.set(e.arena, ordered.items),
    };
}

/// `connectedComponents` (`format-export.ts:493-528`): the components of the
/// graph whose edges join clusters with Dice at least `threshold`, in the
/// order of each component's first member.
fn connectedComponents(e: *Engine, subset: []const usize, sets: []const TokenSet, threshold: f64) Allocator.Error![]const []const usize {
    if (subset.len == 0) return &.{};
    var uf = try UnionFind.init(e.arena, subset.len);
    const max_size_ratio = 2.0 / threshold - 1.0;
    for (0..subset.len) |i| {
        const sa = sets[subset[i]].size();
        if (sa == 0) continue;
        for (i + 1..subset.len) |j| {
            const sb = sets[subset[j]].size();
            if (sb == 0) continue;
            const ratio = if (sa > sb) @as(f64, @floatFromInt(sa)) / @as(f64, @floatFromInt(sb)) else @as(f64, @floatFromInt(sb)) / @as(f64, @floatFromInt(sa));
            if (ratio > max_size_ratio) continue;
            if (diceSorted(sets[subset[i]].sorted, sets[subset[j]].sorted) >= threshold) uf.merge(i, j);
        }
    }
    var order: std.AutoArrayHashMapUnmanaged(usize, usize) = .empty;
    var comps: std.ArrayList(std.ArrayList(usize)) = .empty;
    for (subset, 0..) |member, i| {
        const root = uf.find(i);
        const entry = try order.getOrPut(e.arena, root);
        if (entry.found_existing) {
            try comps.items[entry.value_ptr.*].append(e.arena, member);
        } else {
            entry.value_ptr.* = comps.items.len;
            var list: std.ArrayList(usize) = .empty;
            try list.append(e.arena, member);
            try comps.append(e.arena, list);
        }
    }
    const out = try e.arena.alloc([]const usize, comps.items.len);
    for (comps.items, 0..) |list, i| out[i] = list.items;
    return out;
}

const Topic = struct {
    label: []const u8,
    indices: []const usize,
};

/// What the labeller reads of the clusters of one kind.
const TopicInput = struct {
    tokens: []const TopicTokens,
    sets: []const TokenSet,
    /// Document frequency per token id.
    df: []const usize,
    total: usize,
};

/// Ordering of `a.localeCompare(b)` for the display forms.
fn lessDisplay(count_a: usize, str_a: []const u8, count_b: usize, str_b: []const u8) bool {
    if (count_a != count_b) return count_a > count_b;
    const la = utf16Len(str_a);
    const lb = utf16Len(str_b);
    if (la != lb) return la < lb;
    return compareCollation(str_a, str_b) < 0;
}

const Forms = std.StringArrayHashMapUnmanaged(usize);

fn bestForm(forms: *const Forms) []const u8 {
    var best: usize = 0;
    const keys = forms.keys();
    const counts = forms.values();
    for (1..keys.len) |i| {
        if (lessDisplay(counts[i], keys[i], counts[best], keys[best])) best = i;
    }
    return keys[best];
}

fn capitalizeWords(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, text);
    var at_start = true;
    for (out) |*c| {
        if (c.* == ' ') {
            at_start = true;
        } else {
            if (at_start) c.* = std.ascii.toUpper(c.*);
            at_start = false;
        }
    }
    return out;
}

/// `computeTopicLabel` (`format-export.ts:666-765`): the dominant ordered
/// bigram, else the top two c-TF-IDF tokens.
fn computeTopicLabel(e: *Engine, indices: []const usize, input: TopicInput) Allocator.Error![]const u8 {
    const arena = e.arena;
    // Bigram path: the most frequent ordered adjacent pair in the topic.
    const BigramStats = struct { count: usize, surface: Forms };
    var bigrams: std.StringArrayHashMapUnmanaged(BigramStats) = .empty;
    for (indices) |idx| {
        const arr = input.tokens[idx].ordered;
        const surf = input.tokens[idx].surface;
        if (arr.len < 2) continue;
        for (0..arr.len - 1) |i| {
            const bg = try std.fmt.allocPrint(arena, "{s} {s}", .{ arr[i], arr[i + 1] });
            const entry = try bigrams.getOrPut(arena, bg);
            if (!entry.found_existing) entry.value_ptr.* = .{ .count = 0, .surface = .empty };
            entry.value_ptr.count += 1;
            const surface_bg = try std.fmt.allocPrint(arena, "{s} {s}", .{ surf[i], surf[i + 1] });
            const form = try entry.value_ptr.surface.getOrPut(arena, surface_bg);
            if (!form.found_existing) form.value_ptr.* = 0;
            form.value_ptr.* += 1;
        }
    }
    if (bigrams.count() > 0) {
        // `sort(...)[0]` of a stable sort by count: the first of the largest.
        var top: usize = 0;
        const counts = bigrams.values();
        for (1..counts.len) |i| {
            if (counts[i].count > counts[top].count) top = i;
        }
        const threshold = @max(3, ceilThirtyPercent(indices.len));
        if (counts[top].count >= threshold) {
            const display = bestForm(&counts[top].surface);
            const label = try capitalizeWords(arena, display);
            return if (label.len > 40) label[0..40] else label;
        }
    }

    // Fallback: the top two c-TF-IDF tokens.
    var tf: std.AutoArrayHashMapUnmanaged(u32, usize) = .empty;
    for (indices) |idx| {
        for (input.sets[idx].ordered) |token| {
            const entry = try tf.getOrPut(arena, token);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }
    const TokenScore = struct { token: u32, score: f64 };
    const scored = try arena.alloc(TokenScore, tf.count());
    const token_names = e.interner.map.keys();
    for (tf.keys(), tf.values(), 0..) |token, count, i| {
        const tf_sat = @log2(1.0 + @as(f64, @floatFromInt(count)));
        const df: f64 = @floatFromInt(if (input.df[token] == 0) 1 else input.df[token]);
        const idf = @log(1.0 + @as(f64, @floatFromInt(input.total)) / df);
        const len_weight: f64 = if (token_names[token].len <= 3) 0.6 else 1;
        scored[i] = .{ .token = token, .score = tf_sat * idf * len_weight };
    }
    if (scored.len == 0) return "Observations";
    std.sort.block(TokenScore, scored, {}, struct {
        fn less(_: void, a: TokenScore, b: TokenScore) bool {
            return b.score - a.score < 0;
        }
    }.less);

    var picked: std.ArrayList(TokenScore) = .empty;
    for (scored) |cand| {
        if (picked.items.len >= 2) break;
        const ct = token_names[cand.token];
        var dup = false;
        for (picked.items) |p| {
            const pt = token_names[p.token];
            if (std.mem.startsWith(u8, pt, ct) or std.mem.startsWith(u8, ct, pt) or
                (pt.len >= 4 and ct.len >= 4 and std.mem.eql(u8, pt[0..4], ct[0..4])))
            {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        try picked.append(arena, cand);
    }
    const final = if (picked.items.len > 0) picked.items else scored[0..@min(2, scored.len)];

    // The surface form of each stem, by how often the topic uses it.
    var display: std.StringArrayHashMapUnmanaged(Forms) = .empty;
    for (indices) |idx| {
        const stems = input.tokens[idx].ordered;
        const surf = input.tokens[idx].surface;
        for (stems, surf) |stem, surface| {
            const forms = try display.getOrPut(arena, stem);
            if (!forms.found_existing) forms.value_ptr.* = .empty;
            const form = try forms.value_ptr.getOrPut(arena, surface);
            if (!form.found_existing) form.value_ptr.* = 0;
            form.value_ptr.* += 1;
        }
    }
    var label: std.ArrayList(u8) = .empty;
    for (final, 0..) |s, i| {
        const stem = token_names[s.token];
        const shown = if (display.getPtr(stem)) |forms| bestForm(forms) else stem;
        if (i > 0) try label.append(arena, ' ');
        try label.appendSlice(arena, shown);
        label.items[label.items.len - shown.len] = std.ascii.toUpper(shown[0]);
    }
    return if (label.items.len > 40) label.items[0..40] else label.items;
}

/// `Math.ceil(n * 0.3)` for the small counts a topic holds.
fn ceilThirtyPercent(n: usize) usize {
    return @intFromFloat(@ceil(@as(f64, @floatFromInt(n)) * 0.3));
}

fn splitComponents(
    e: *Engine,
    components: []const []const usize,
    input: TopicInput,
    threshold: f64,
    depth: usize,
    out: *std.ArrayList(Topic),
) Allocator.Error!void {
    for (components) |comp| {
        if (comp.len <= max_component_size) {
            if (comp.len >= min_topic_size) {
                try out.append(e.arena, .{ .label = try computeTopicLabel(e, comp, input), .indices = comp });
            }
            continue;
        }
        // A large component is re-clustered at a stricter threshold.
        const next = threshold + topic_split_step;
        if (next >= 0.9 or depth >= max_split_depth) {
            try out.append(e.arena, .{ .label = try computeTopicLabel(e, comp, input), .indices = comp });
            continue;
        }
        const sub = try connectedComponents(e, comp, input.sets, next);
        if (sub.len <= 1) {
            try out.append(e.arena, .{ .label = try computeTopicLabel(e, comp, input), .indices = comp });
            continue;
        }
        try splitComponents(e, sub, input, next, depth + 1, out);
    }
}

/// One cluster's topic label, in the `Map` insertion order of the package.
const Assignment = struct { cluster: usize, label: []const u8 };

/// `assignTopics` / `assignReflectionTopics` (`format-export.ts:542-589`,
/// `:773-818`): hierarchical Dice-graph clustering with c-TF-IDF labels.
/// Clusters of components under five members have no topic.
fn assignTopics(e: *Engine, recs: []const Rec, clusters: []const Cluster) Allocator.Error![]const Assignment {
    if (clusters.len < min_topic_size) return &.{};
    const tokens = try e.arena.alloc(TopicTokens, clusters.len);
    const sets = try e.arena.alloc(TokenSet, clusters.len);
    for (clusters, 0..) |c, i| {
        tokens[i] = try topicTokens(e, recs[c.rep].item.content);
        sets[i] = tokens[i].set;
    }
    const df = try e.arena.alloc(usize, e.interner.map.count());
    @memset(df, 0);
    for (sets) |set| for (set.ordered) |t| {
        df[t] += 1;
    };
    const input: TopicInput = .{ .tokens = tokens, .sets = sets, .df = df, .total = clusters.len };
    const all = try e.arena.alloc(usize, clusters.len);
    for (all, 0..) |*slot, i| slot.* = i;
    const level1 = try connectedComponents(e, all, sets, topic_similarity_threshold);
    var topics: std.ArrayList(Topic) = .empty;
    try splitComponents(e, level1, input, topic_similarity_threshold, 0, &topics);
    if (topics.items.len == 0) return &.{};
    std.sort.block(Topic, topics.items, {}, struct {
        fn less(_: void, a: Topic, b: Topic) bool {
            return a.indices.len > b.indices.len;
        }
    }.less);
    var out: std.ArrayList(Assignment) = .empty;
    for (topics.items) |topic| {
        for (topic.indices) |idx| try out.append(e.arena, .{ .cluster = idx, .label = topic.label });
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// The artifact.
// ---------------------------------------------------------------------------

fn titleCase(tier: Relevance) []const u8 {
    return switch (tier) {
        .critical => "Critical",
        .high => "High",
        .medium => "Medium",
        .low => "Low",
    };
}

const Scored = struct { cluster: usize, score: f64, flat: []const u8 };

fn joinParts(arena: Allocator, parts: []const []const u8, sep: []const u8) Allocator.Error![]const u8 {
    return std.mem.join(arena, sep, parts);
}

/// `emitBullets` (`format-export.ts:864-889`).
fn emitBullet(
    e: *Engine,
    recs: []const Rec,
    c: Cluster,
    label: ?[]const u8,
    flat: []const u8,
) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (try relativeTime(e.arena, recs[c.rep].item.timestamp, e.now_ms, e.zone)) |age| try parts.append(e.arena, age);
    if (c.distinct_sessions > 1) try parts.append(e.arena, try std.fmt.allocPrint(e.arena, "across {d} sessions", .{c.distinct_sessions}));
    if (c.occurrences > 1 and c.occurrences > c.distinct_sessions)
        try parts.append(e.arena, try std.fmt.allocPrint(e.arena, "recorded {d}×", .{c.occurrences}));
    if (c.hidden_variants > 0)
        try parts.append(e.arena, try std.fmt.allocPrint(e.arena, "+{d} variant{s}", .{ c.hidden_variants, if (c.hidden_variants == 1) "" else "s" }));
    const meta = if (parts.items.len > 0) try std.fmt.allocPrint(e.arena, " *({s})*", .{try joinParts(e.arena, parts.items, " · ")}) else "";
    const badge = if (label) |l| try std.fmt.allocPrint(e.arena, " **[{s}]**", .{l}) else "";
    return std.fmt.allocPrint(e.arena, "-{s} {s}{s}", .{ badge, flat, meta });
}

fn lessScored(_: void, a: Scored, b: Scored) bool {
    const diff = b.score - a.score;
    if (diff != 0 and !std.math.isNan(diff)) return diff < 0;
    return compareCollation(b.flat, a.flat) < 0;
}

/// `renderScoredBullets` (`format-export.ts:897-918`).
fn renderScoredBullets(
    e: *Engine,
    recs: []const Rec,
    clusters: []const Cluster,
    labels: []const ?[]const u8,
    coverage_index: *const std.StringArrayHashMapUnmanaged(usize),
    lines: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const scored = try e.arena.alloc(Scored, clusters.len);
    for (clusters, 0..) |c, i| {
        scored[i] = .{
            .cluster = i,
            .score = try clusterScore(e, recs, c, c.best_relevance, try clusterCoverage(e.arena, c, coverage_index)),
            .flat = try flatten(e.arena, recs[c.rep].item.content),
        };
    }
    std.sort.block(Scored, scored, {}, lessScored);
    for (scored) |s| {
        try lines.append(e.arena, try emitBullet(e, recs, clusters[s.cluster], labels[s.cluster], s.flat));
    }
}

fn lessReflection(_: void, a: Scored, b: Scored) bool {
    return b.score - a.score < 0;
}

fn isNotDropped(item: Item, dropped: *const std.StringArrayHashMapUnmanaged(void)) bool {
    const id = item.id orelse return true;
    if (id.len == 0) return true;
    return !dropped.contains(id);
}

/// `buildExportMarkdown` (`format-export.ts:926-1143`): the distilled artifact
/// and its counters. The result is allocated with `gpa`.
pub fn buildExportMarkdown(gpa: Allocator, corpus: *const Corpus, opts: Options) !Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var e: Engine = .{
        .gpa = gpa,
        .arena = arena,
        .density = try Density.init(gpa),
        .zone = opts.zone,
        .now_ms = opts.now_ms,
        .row_a = try arena.alloc(usize, norm_cap + 2),
        .row_b = try arena.alloc(usize, norm_cap + 2),
    };
    defer e.density.deinit();

    var dropped: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (corpus.dropped_ids) |id| try dropped.put(arena, id, {});

    // Dropper-pruned ids never render in the body.
    var branch_obs_items: std.ArrayList(Item) = .empty;
    var orphan_obs_items: std.ArrayList(Item) = .empty;
    for (corpus.observations) |o| {
        if (!isNotDropped(o, &dropped)) continue;
        if (o.source == .orphan) try orphan_obs_items.append(arena, o) else try branch_obs_items.append(arena, o);
    }
    var branch_refl_items: std.ArrayList(Item) = .empty;
    var orphan_refl_items: std.ArrayList(Item) = .empty;
    for (corpus.reflections) |r| {
        if (r.source == .orphan) try orphan_refl_items.append(arena, r) else try branch_refl_items.append(arena, r);
    }

    const obs = try e.recs(branch_obs_items.items);
    const orphan_obs = try e.recs(orphan_obs_items.items);
    const refl = try e.recs(branch_refl_items.items);

    const obs_clusters = try clusterItems(&e, obs, .{ .fuzzy = true, .sorensen = true, .observations = true });
    const refl_clusters = try clusterItems(&e, refl, .{ .fuzzy = true, .sorensen = true, .observations = false });
    const orphan_clusters = try clusterItems(&e, orphan_obs, .{ .observations = true });

    const coverage_index = try buildCoverageIndex(arena, refl);

    // Viability gate on the branch clusters.
    var viable: std.ArrayList(Cluster) = .empty;
    for (obs_clusters) |c| {
        if (try passesViability(arena, obs, c, try clusterCoverage(arena, c, &coverage_index))) try viable.append(arena, c);
    }
    const observations_filtered = obs_clusters.len - viable.items.len;

    // Reflection-wins cross-section suppression.
    const suppression = try suppressCoveredByReflections(&e, obs, viable.items, refl, refl_clusters);
    const kept = suppression.kept;

    // Orphan gate: only clusters seen across at least two orphaned sessions.
    var viable_orphans: std.ArrayList(Cluster) = .empty;
    for (orphan_clusters) |c| {
        if (c.distinct_sessions >= 2) try viable_orphans.append(arena, c);
    }

    // Reflection-first topics: the reflections label the topics and the
    // observations inherit them through the ids they are cited by.
    const refl_topics = try assignTopics(&e, refl, refl_clusters);
    const obs_tier = try buildObsTierMap(arena, obs);

    var obs_id_to_cluster: std.StringArrayHashMapUnmanaged(usize) = .empty;
    for (kept, 0..) |c, ci| {
        for (c.all_ids) |id| try obs_id_to_cluster.put(arena, id, ci);
    }
    const Best = struct { label: []const u8, rank: f64 };
    var best: std.AutoArrayHashMapUnmanaged(usize, Best) = .empty;
    for (refl_topics) |assignment| {
        const rc = refl_clusters[assignment.cluster];
        const rank = tierWeight(inferReflectionTier(refl[rc.rep], &obs_tier));
        for (refl[rc.rep].item.supporting_observation_ids) |obs_id| {
            const target = obs_id_to_cluster.get(obs_id) orelse continue;
            const entry = try best.getOrPut(arena, target);
            if (!entry.found_existing or rank > entry.value_ptr.rank) entry.value_ptr.* = .{ .label = assignment.label, .rank = rank };
        }
    }

    // Fallback: observation-cluster topics for the unassigned observations.
    var unassigned: std.ArrayList(Cluster) = .empty;
    var unassigned_index: std.ArrayList(usize) = .empty;
    for (kept, 0..) |c, ci| {
        if (best.contains(ci)) continue;
        try unassigned.append(arena, c);
        try unassigned_index.append(arena, ci);
    }
    const fallback = try assignTopics(&e, obs, unassigned.items);

    // The merged assignment, in the order the package's `Map` holds it.
    const labels = try arena.alloc(?[]const u8, kept.len);
    @memset(labels, null);
    var label_order: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (best.keys(), best.values()) |ci, b| {
        labels[ci] = b.label;
        try label_order.put(arena, b.label, {});
    }
    for (fallback) |assignment| {
        const ci = unassigned_index.items[assignment.cluster];
        if (labels[ci] != null) continue;
        labels[ci] = assignment.label;
        try label_order.put(arena, assignment.label, {});
    }
    const topic_groups = label_order.count();

    var sections: std.ArrayList([]const u8) = .empty;

    // 1. Methodology note.
    const pct_filtered: []const u8 = if (observations_filtered > 0 and obs_clusters.len > 0)
        try std.fmt.allocPrint(arena, "~{d}% of unique clusters removed", .{
            @as(u64, @intFromFloat(@floor(@as(f64, @floatFromInt(observations_filtered)) / @as(f64, @floatFromInt(obs_clusters.len)) * 100.0 + 0.5))),
        })
    else
        "";
    const topic_note: []const u8 = if (topic_groups > 0)
        try std.fmt.allocPrint(arena, " **Topic badges** like **[{s}]** group related items.", .{label_order.keys()[0]})
    else
        "";
    const intro = try std.fmt.allocPrint(arena,
        \\> **⚠️ Best-effort heuristic export — semantic review required.** Ranking, relevance tiers, and topic grouping are heuristic (tier-weighted recency decay, coverage/consensus signals, and c-TF-IDF / Sørensen-Dice similarity) and not ground truth. This artifact is distilled automatically from observational memory and may contain noise, duplicates, or stale observations. The export pushes the most relevant reflections and observations to the top, but agents and humans should verify, distill, and de-duplicate before ingesting into any long-term memory system.
        \\
        \\_This file is a distilled artifact of pi-blackhole's observational memory for this project._
        \\
        \\_Observations carry an LLM-assigned **relevance tier** ([critical] > [high] > [medium] > [low]) and are organized by tier into sections below. The **Reflections** section at the top contains curator-verified insights from a second LLM pass — these are the most authoritative entries._{s} _The **viability gate** filters single-session unsupported low/medium observations as likely transient noise ({s})._
        \\
    , .{ topic_note, pct_filtered });
    try sections.append(arena, intro);

    // 2. Reflections (a standalone top section, tier subheaders).
    if (refl_clusters.len > 0 or orphan_refl_items.items.len > 0) {
        try sections.append(arena, "## Reflections\n");
        for (tier_order) |tier| {
            var tier_clusters: std.ArrayList(usize) = .empty;
            for (refl_clusters, 0..) |c, ci| {
                if (inferReflectionTier(refl[c.rep], &obs_tier) == tier) try tier_clusters.append(arena, ci);
            }
            if (tier_clusters.items.len == 0) continue;
            const scored = try arena.alloc(Scored, tier_clusters.items.len);
            for (tier_clusters.items, 0..) |ci, i| {
                scored[i] = .{ .cluster = ci, .score = try reflectionScore(&e, refl[refl_clusters[ci].rep], refl_clusters[ci], &obs_tier), .flat = "" };
            }
            std.sort.block(Scored, scored, {}, lessReflection);
            var lines: std.ArrayList([]const u8) = .empty;
            try lines.append(arena, try std.fmt.allocPrint(arena, "### {s} reflections", .{titleCase(tier)}));
            try lines.append(arena, "");
            for (scored) |s| {
                const c = refl_clusters[s.cluster];
                var parts: std.ArrayList([]const u8) = .empty;
                if (try relativeTime(arena, refl[c.rep].item.timestamp, opts.now_ms, opts.zone)) |age| try parts.append(arena, age);
                if (c.hidden_variants > 0)
                    try parts.append(arena, try std.fmt.allocPrint(arena, "+{d} variant{s}", .{ c.hidden_variants, if (c.hidden_variants == 1) "" else "s" }));
                const meta = if (parts.items.len > 0) try std.fmt.allocPrint(arena, " *({s})*", .{try joinParts(arena, parts.items, " · ")}) else "";
                try lines.append(arena, try std.fmt.allocPrint(arena, "- {s}{s}", .{ try flatten(arena, refl[c.rep].item.content), meta }));
            }
            try lines.append(arena, "");
            try sections.append(arena, try joinParts(arena, lines.items, "\n"));
        }
        if (orphan_refl_items.items.len > 0) {
            var lines: std.ArrayList([]const u8) = .empty;
            try lines.append(arena, "### Unattributed reflections");
            try lines.append(arena, "");
            for (orphan_refl_items.items) |r| try lines.append(arena, try std.fmt.allocPrint(arena, "- {s}", .{try flatten(arena, r.content)}));
            try lines.append(arena, "");
            try sections.append(arena, try joinParts(arena, lines.items, "\n"));
        }
    }

    // 3. Tier sections with topic badges.
    for (tier_order) |tier| {
        var tier_clusters: std.ArrayList(Cluster) = .empty;
        var tier_labels: std.ArrayList(?[]const u8) = .empty;
        for (kept, 0..) |c, ci| {
            if (c.best_relevance != tier) continue;
            try tier_clusters.append(arena, c);
            try tier_labels.append(arena, labels[ci]);
        }
        if (tier_clusters.items.len == 0) continue;
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(arena, try std.fmt.allocPrint(arena, "## {s}", .{titleCase(tier)}));
        try lines.append(arena, "");
        try renderScoredBullets(&e, obs, tier_clusters.items, tier_labels.items, &coverage_index, &lines);
        try lines.append(arena, "");
        try sections.append(arena, try joinParts(arena, lines.items, "\n"));
    }

    // 4. Notes.
    var notes: std.ArrayList([]const u8) = .empty;
    if (dropped.count() > 0) try notes.append(arena, try std.fmt.allocPrint(arena, "- {d} observation ids were pruned by the dropper pipeline; entries carrying those ids are excluded from this export.", .{dropped.count()}));
    if (observations_filtered > 0) try notes.append(arena, try std.fmt.allocPrint(arena, "- {d} clusters failed the viability gate (single-session, unsupported, low/medium relevance) and are excluded from the body.", .{observations_filtered}));
    if (suppression.suppressed > 0) try notes.append(arena, try std.fmt.allocPrint(arena, "- {d} observation clusters restating rendered reflections are excluded from the body (reflection-wins suppression).", .{suppression.suppressed}));
    if (notes.items.len > 0) {
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(arena, "## Notes");
        try lines.append(arena, "");
        try lines.appendSlice(arena, notes.items);
        try lines.append(arena, "");
        try sections.append(arena, try joinParts(arena, lines.items, "\n"));
    }

    // 5. Unattributed pending memory.
    if (viable_orphans.items.len > 0 or orphan_refl_items.items.len > 0) {
        var body: std.ArrayList([]const u8) = .empty;
        try body.append(arena, "_These entries come from pending buffers whose sessions no longer exist on disk; project attribution was impossible._");
        try body.append(arena, "");
        if (viable_orphans.items.len > 0) {
            const orphan_topics = try assignTopics(&e, orphan_obs, viable_orphans.items);
            const orphan_labels = try arena.alloc(?[]const u8, viable_orphans.items.len);
            @memset(orphan_labels, null);
            for (orphan_topics) |a| orphan_labels[a.cluster] = a.label;
            try body.append(arena, try std.fmt.allocPrint(arena, "**{d} observations** ({d} raw, only cross-session survivors shown):", .{ viable_orphans.items.len, orphan_obs_items.items.len }));
            try body.append(arena, "");
            try renderScoredBullets(&e, orphan_obs, viable_orphans.items, orphan_labels, &coverage_index, &body);
            try body.append(arena, "");
        }
        if (orphan_refl_items.items.len > 0) {
            try body.append(arena, try std.fmt.allocPrint(arena, "**{d} reflections:**", .{orphan_refl_items.items.len}));
            try body.append(arena, "");
            for (orphan_refl_items.items) |r| try body.append(arena, try std.fmt.allocPrint(arena, "- {s}", .{try flatten(arena, r.content)}));
            try body.append(arena, "");
        }
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(arena, "## Unattributed pending memory");
        try lines.append(arena, "");
        try lines.appendSlice(arena, body.items);
        try sections.append(arena, try joinParts(arena, lines.items, "\n"));
    }

    // The counters.
    const stats: Stats = .{
        .sessions_considered = corpus.sessions_considered,
        .files_with_markers = corpus.files_with_markers,
        .observations_total = obs.len + orphan_obs.len,
        .observations_clustered = obs_clusters.len,
        .observations_rendered = kept.len,
        .observations_filtered = observations_filtered,
        .suppressed_by_reflections = suppression.suppressed,
        .duplicates_collapsed = obs.len - obs_clusters.len,
        .reflections_total = corpus.reflections.len,
        .dropped_excluded = dropped.count(),
        .orphaned_observations = orphan_obs.len,
        .orphaned_reflections = orphan_refl_items.items.len,
        .orphaned_sessions = corpus.orphaned_sessions,
        .topic_groups = topic_groups,
    };

    // The header, then the sections joined by a newline.
    const iso = pi.isoFromUnixMs(opts.now_ms);
    var stamp: [16]u8 = undefined;
    @memcpy(&stamp, iso[0..16]);
    if (stamp[10] == 'T') stamp[10] = ' ';
    const filtered_note = if (observations_filtered > 0) try std.fmt.allocPrint(arena, ", {d} filtered by viability gate", .{observations_filtered}) else "";
    const covered_note = if (suppression.suppressed > 0) try std.fmt.allocPrint(arena, ", {d} covered by reflections", .{suppression.suppressed}) else "";
    const header = try std.fmt.allocPrint(
        arena,
        "# Project memory export — {s}\n\n_Generated {s} UTC · {d} sessions scanned · {d} observations ({d} unique after dedup, {d} rendered{s}{s}) · {d} reflections_\n",
        .{ opts.title, &stamp, corpus.sessions_considered, obs.len + orphan_obs.len, obs_clusters.len, kept.len, filtered_note, covered_note, corpus.reflections.len },
    );
    const body = try joinParts(arena, sections.items, "\n");
    const markdown = try std.mem.concat(gpa, u8, &.{ header, body });
    return .{ .markdown = markdown, .stats = stats };
}

// ---------------------------------------------------------------------------
// The machine's zone.
// ---------------------------------------------------------------------------

const builtin = @import("builtin");

const PosixTm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

const WinTimeZone = extern struct {
    bias: i32,
    standard_name: [32]u16,
    standard_date: [8]u16,
    standard_bias: i32,
    daylight_name: [32]u16,
    daylight_date: [8]u16,
    daylight_bias: i32,
};

/// The machine's offset from UTC, in milliseconds east, at a wall-clock
/// instant. POSIX asks `localtime_r` twice (the wall time as a first guess of
/// the instant, then the instant that guess implies), which settles the offset
/// on either side of a daylight-saving change. Windows has only the current
/// bias to give (`GetTimeZoneInformation`), so a stamp from the other side of a
/// daylight-saving change can be an hour off.
fn resolveSystem(wall_ms: i64) i64 {
    if (builtin.os.tag == .windows) {
        const k = struct {
            extern "kernel32" fn GetTimeZoneInformation(info: *WinTimeZone) callconv(.winapi) u32;
        };
        var info = std.mem.zeroes(WinTimeZone);
        const kind = k.GetTimeZoneInformation(&info);
        const extra: i32 = if (kind == 2) info.daylight_bias else info.standard_bias;
        return -@as(i64, info.bias + extra) * 60_000;
    }
    if (!builtin.link_libc) return 0;
    const c = struct {
        extern "c" fn localtime_r(time: *const i64, result: *PosixTm) ?*PosixTm;
    };
    const seconds = @divFloor(wall_ms, 1000);
    var offset: i64 = 0;
    for (0..2) |_| {
        const probe: i64 = seconds - offset;
        var tm = std.mem.zeroes(PosixTm);
        if (c.localtime_r(&probe, &tm) == null) return 0;
        offset = tm.gmtoff;
    }
    return offset * 1000;
}

/// The zone `Date.parse` reads zoneless timestamps in on this machine.
pub fn systemZone() Zone {
    return .{ .resolver = &resolveSystem };
}
