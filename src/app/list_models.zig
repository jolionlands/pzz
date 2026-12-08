//! Pure renderer for `--list-models [search]` (slice m9).
//!
//! This file does no I/O at all: no filesystem, no clock, no environment, no
//! stdout. It turns a registry slice plus an optional search needle into the
//! text the CLI prints; the caller owns the allocator, the registry and the
//! write. That keeps the whole command testable without a terminal.
//!
//! PI PARITY (the subset implemented here):
//!   - `--list-models` with no argument, or with a blank one: every registry
//!     entry, in registry order.
//!   - `--list-models <search>`: only the entries the needle matches, still in
//!     registry order. The needle is a `model_patterns.Pattern`, so
//!     `provider/id`, `claude-*` globs, bare fuzzy substrings and a trailing
//!     `:thinking` suffix all behave exactly as they do for `--models`.
//!   - an explicit message when the needle matches nothing, or when the
//!     registry is empty; an empty table is never printed silently.
//!   - `renderRanked`: the same table with the strongest match first, for the
//!     pickers where relevance beats position.
//!   - `renderAvailablePi`: pi's six-column table for a Pi-profile run, with
//!     only the models pz can call: the models of the providers that have a
//!     usable credential.
//!
//! NOT implemented here, on purpose:
//!   - argv parsing, loading `models.json`, or printing: the caller does that
//!     and hands over `[]Entry`.
//!   - colour, paging and width caps: columns are padded with spaces to the
//!     widest cell, measured in bytes, which is exact for the ASCII ids and
//!     provider names the registry holds.
//!   - validation of the entries themselves (that is the registry loader's
//!     job, and it fails closed there).
//!
//! Matching is not reimplemented: filtering, ranking, glob and thinking-suffix
//! rules all live in `model_patterns.zig`, the only non-std import.

const std = @import("std");
const patterns = @import("model_patterns.zig");
const models_json = @import("../core/providers/models_json.zig");
const core_models = @import("../core/providers/models.zig");
const pi_builtin_catalog = @import("pi_builtin_catalog.zig");
const no_grow = @import("../core/no_grow.zig");
const locale_order = @import("../core/locale_order.zig");

/// One registry row as the CLI knows it: enough to filter it, enough to show it.
pub const Entry = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8,
    /// The context window, when the row's source knows it.
    context_window: ?u32 = null,
    /// The reply-length cap, when the row's source knows it.
    max_tokens: ?u32 = null,
    /// The model reasons, when the row's source knows it.
    reasoning: bool = false,
    /// The model takes images, when the row's source knows it.
    images: bool = false,
};

/// Allocator failures, a write failure into the returned buffer, and the
/// matcher's parse failures. A malformed needle is a hard error: it never
/// degrades into "list everything".
pub const Error = std.mem.Allocator.Error || std.Io.Writer.Error || patterns.ParseError || error{
    /// A built-in id pz's own model table no longer knows.
    UnknownBuiltinModel,
};

/// Two spaces between columns.
const column_gap = "  ";
const provider_header = "PROVIDER";
const id_header = "ID";
const name_header = "NAME";

/// Printed when the registry holds no entries at all (no models.json and no
/// built-ins); the caller may add context around it.
pub const no_models_message = "No models configured.\n";

/// The line printed when a search matches nothing. Split so the writer can be
/// sized for it exactly.
const no_match_prefix = "No models match \"";
const no_match_suffix = "\".\n";

/// Number of `patterns.Rank` values, so the ranked filter can bucket by rank
/// without hard-coding the enum's size.
const rank_count = @typeInfo(patterns.Rank).@"enum".field_values.len;

/// Render `--list-models [search]`.
///
/// Rows come out in registry order, one per line, and every line - including
/// the last - ends with `\n`, so the caller can write the slice as it is.
/// Lines never carry trailing spaces: the last column of a line is written
/// unpadded, and a row without a name stops after its id.
///
/// Returns `error.EmptyPattern` for a needle that is not a usable pattern.
pub fn render(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    needle: ?[]const u8,
) Error![]u8 {
    const rows = try filterRegistryOrder(alloc, entries, needle);
    defer alloc.free(rows);
    return writeTable(alloc, entries, rows, needle);
}

/// Same table as `render`, strongest match first, registry order within one
/// rank. With a null or blank needle this is identical to `render`.
pub fn renderRanked(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    needle: ?[]const u8,
) Error![]u8 {
    const rows = try filterRankOrder(alloc, entries, needle);
    defer alloc.free(rows);
    return writeTable(alloc, entries, rows, needle);
}

/// The matched rows in registry order. A null or blank needle keeps every
/// entry. Exposed for callers that want the rows and not the text.
pub fn filterRegistryOrder(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    needle: ?[]const u8,
) Error![]Entry {
    const pattern = try parseNeedle(needle) orelse return alloc.dupe(Entry, entries);

    // The list grows as the rows are collected, and a growth that succeeds in
    // place asks for no block while a refused growth asks for one. The number
    // of blocks the filter asks for would then follow the heap layout, and an
    // allocation-failure sweep over a body that lists the models would reach
    // a different number of failure points each time. The list grows through
    // an allocator that never grows a block in place, so the count follows
    // from the registry alone. The rows belong to `alloc` all the same.
    var grow = no_grow.NoGrow.init(alloc);
    const list_alloc = grow.allocator();
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(list_alloc);
    for (entries) |row| {
        if (pattern.matches(.{ .provider = row.provider, .id = row.id })) {
            try out.append(list_alloc, row);
        }
    }
    return out.toOwnedSlice(list_alloc);
}

/// The matched rows, strongest match first, registry order within one rank.
///
/// Rows are bucketed by `patterns.Rank` and the buckets are drained from the
/// strongest to the weakest instead of being sorted: the ranks are a small
/// closed set, and appending while walking the registry keeps each bucket in
/// registry order. The result is the ordering `model_patterns.select` defines,
/// carried over to whole rows so `name` (and duplicate ids) survive.
pub fn filterRankOrder(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    needle: ?[]const u8,
) Error![]Entry {
    const pattern = try parseNeedle(needle) orelse return alloc.dupe(Entry, entries);

    // The buckets grow as the rows are collected, and a growth that succeeds
    // in place asks for no block while a refused growth asks for one. The
    // number of blocks the filter asks for would then follow the heap layout,
    // and an allocation-failure sweep over a body that lists the models would
    // reach a different number of failure points each time. The buckets grow
    // through an allocator that never grows a block in place, so the count
    // follows from the registry alone. The rows belong to `alloc` all the
    // same.
    var grow = no_grow.NoGrow.init(alloc);
    const list_alloc = grow.allocator();
    var buckets: [rank_count]std.ArrayList(Entry) = undefined;
    for (&buckets) |*bucket| bucket.* = .empty;
    defer for (&buckets) |*bucket| bucket.deinit(list_alloc);

    var total: usize = 0;
    for (entries) |row| {
        const rank = pattern.rank(.{ .provider = row.provider, .id = row.id });
        if (rank == .none) continue;
        try buckets[@intFromEnum(rank)].append(list_alloc, row);
        total += 1;
    }

    const out = try alloc.alloc(Entry, total);
    var i: usize = 0;
    var r = rank_count;
    while (r > 0) {
        r -= 1;
        for (buckets[r].items) |row| {
            out[i] = row;
            i += 1;
        }
    }
    return out;
}

/// The needle as a pattern, or null when there is nothing to filter on. Only a
/// blank needle is null; a malformed one still errors.
fn parseNeedle(needle: ?[]const u8) Error!?patterns.Pattern {
    const raw = needle orelse return null;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    return try patterns.Pattern.parse(raw);
}

fn writeTable(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    rows: []const Entry,
    needle: ?[]const u8,
) Error![]u8 {
    // The writer grows its buffer as it writes and hands the buffer over at
    // the end. A growth that succeeds in place asks for no block while a
    // refused growth asks for one, so the number of blocks the table asks
    // for would follow the heap layout, and an allocation-failure sweep over
    // a body that lists the models would reach a different number of failure
    // points each time. The writer grows through an allocator that never
    // grows a block in place, so the count follows from the rows alone. The
    // text belongs to `alloc` all the same.
    var grow = no_grow.NoGrow.init(alloc);
    const text_alloc = grow.allocator();
    if (rows.len == 0) {
        if (entries.len == 0) {
            var out: std.Io.Writer.Allocating = try .initCapacity(text_alloc, no_models_message.len);
            errdefer out.deinit();
            try out.writer.writeAll(no_models_message);
            return out.toOwnedSlice();
        }
        const raw = std.mem.trim(u8, needle orelse "", " \t\r\n");
        var out: std.Io.Writer.Allocating = try .initCapacity(text_alloc, no_match_prefix.len + raw.len + no_match_suffix.len);
        errdefer out.deinit();
        try out.writer.print("{s}{s}{s}", .{ no_match_prefix, raw, no_match_suffix });
        return out.toOwnedSlice();
    }

    // The name column exists only when some row carries one, so a registry
    // without names renders exactly like the model_patterns view of it.
    const with_name = anyNamed(rows);
    var provider_w = provider_header.len;
    var id_w = id_header.len;
    for (rows) |row| {
        provider_w = @max(provider_w, row.provider.len);
        id_w = @max(id_w, row.id.len);
    }

    // Exact capacity up front. The writer grows a block in place when it can,
    // and a failed resize changes the allocation count, so an allocation-failure
    // sweep sees a different sequence of failures on different heap layouts.
    // The cells are padded to the column widths and the name column adds a
    // third one, so the size has to cover the widths, not only the cell text.
    var capacity: usize = provider_w + column_gap.len + 1; // provider cell, gap, newline
    capacity += if (with_name) id_w + column_gap.len + name_header.len else id_header.len;
    for (rows) |row| {
        capacity += provider_w + column_gap.len + 1;
        capacity += if (with_name and row.name.len != 0) id_w + column_gap.len + row.name.len else row.id.len;
    }

    var out: std.Io.Writer.Allocating = try .initCapacity(text_alloc, capacity);
    errdefer out.deinit();
    const w = &out.writer;

    try writeCell(w, provider_header, provider_w);
    try w.writeAll(column_gap);
    if (with_name) {
        try writeCell(w, id_header, id_w);
        try w.writeAll(column_gap);
        try w.writeAll(name_header);
    } else {
        try w.writeAll(id_header);
    }
    try w.writeByte('\n');

    for (rows) |row| {
        try writeCell(w, row.provider, provider_w);
        try w.writeAll(column_gap);
        // Pad a column only when something follows it on the line, so no line
        // ends in whitespace.
        if (with_name and row.name.len != 0) {
            try writeCell(w, row.id, id_w);
            try w.writeAll(column_gap);
            try w.writeAll(row.name);
        } else {
            try w.writeAll(row.id);
        }
        try w.writeByte('\n');
    }
    return out.toOwnedSlice();
}

fn anyNamed(rows: []const Entry) bool {
    for (rows) |row| {
        if (std.mem.trim(u8, row.name, " \t\r\n").len != 0) return true;
    }
    return false;
}

// --- pi's six-column table -------------------------------------------------

/// The column headers of pi's `--list-models` table. The column set and the
/// cell values are pi's; the header case follows pz's own tables.
const pi_headers = [_][]const u8{ "PROVIDER", "MODEL", "CONTEXT", "MAX-OUT", "THINKING", "IMAGES" };

/// The rows `pz --list-models` shows, with the columns pi's table carries.
///
/// `builtins` are the built-in model ids and `custom` is the user's
/// models.json. A built-in row carries the context window and the thinking
/// flag from pz's own model table; a models.json row carries what the file
/// states. The caller owns the rows.
pub fn rowsFor(
    alloc: std.mem.Allocator,
    builtins: []const []const u8,
    custom: ?models_json.Config,
) Error![]Entry {
    var custom_count: usize = 0;
    if (custom) |c| {
        for (c.providers) |p| custom_count += p.models.len;
    }
    const rows = try alloc.alloc(Entry, builtins.len + custom_count);
    errdefer alloc.free(rows);

    for (builtins, 0..) |id, i| {
        const info = core_models.findModel(id) orelse return error.UnknownBuiltinModel;
        rows[i] = .{
            .provider = @tagName(info.provider),
            .id = info.name,
            .name = "",
            .context_window = info.ctx_win,
            .reasoning = info.thinking,
        };
    }
    var next = builtins.len;
    if (custom) |c| {
        for (c.providers) |p| {
            for (p.models) |m| {
                rows[next] = .{
                    .provider = p.name,
                    .id = m.id,
                    .name = m.name,
                    .context_window = if (m.context_window == 0) null else m.context_window,
                    .max_tokens = if (m.max_tokens == 0) null else m.max_tokens,
                    .reasoning = m.reasoning,
                    .images = m.modelSupports("image"),
                };
                next += 1;
            }
        }
    }
    return rows;
}

/// Render pi's six-column `--list-models` table: provider, model, context,
/// max-out, thinking and images.
///
/// Rows come out in registry order, one per line, and every line ends with
/// `\n`. No line ends in whitespace: the last column is written unpadded.
pub fn renderPi(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    needle: ?[]const u8,
) Error![]u8 {
    const matched = try filterRegistryOrder(alloc, entries, needle);
    defer alloc.free(matched);
    // pi sorts by provider, then by model id, with `localeCompare`.
    const rows = try alloc.dupe(Entry, matched);
    defer alloc.free(rows);
    std.sort.pdq(Entry, rows, {}, lessPiRow);
    return writePiTable(alloc, entries, rows, needle);
}

fn lessPiRow(_: void, a: Entry, b: Entry) bool {
    const by_provider = locale_order.order(a.provider, b.provider);
    if (by_provider != .eq) return by_provider == .lt;
    return locale_order.lessThan(a.id, b.id);
}

// --- the availability rule --------------------------------------------------

/// The credential pz has, as the `--list-models` availability rule reads it.
///
/// The rule is pi's (`ModelRuntime.getAvailable`): a provider is listed when
/// its auth check passes. For a `models.json` provider that means a usable
/// `apiKey` - a literal key, a `$VAR` that is set, or a `!command` - and for
/// pz's own built-in providers it means the key in the environment or a
/// credential in pz's own store.
pub const Availability = struct {
    /// The environment a `$VAR` apiKey spec reads, and the built-in
    /// providers' own key variables.
    env: models_json.EnvLookup,
    /// The built-in providers pz has a credential for besides the
    /// environment's: pz's own credential store names them, and the prepared
    /// route counts as one. The rule reads them together with the provider's
    /// key variables, so a caller may pass either source or both.
    builtin_providers: []const []const u8 = &.{},
    /// The providers whose credential pz holds: pz's own store and the
    /// profile's `auth.json` name them. pi's availability rule is an auth
    /// check, so a provider with a stored credential is available even when
    /// its file names no `apiKey`.
    credentialed: []const []const u8 = &.{},
    /// The provider pz prepared itself (the Hub route): it holds the
    /// harness's credential, so it is listed whatever its file says.
    prepared_provider: ?[]const u8 = null,
};

/// The built-in providers pz ships with, and the environment variables that
/// hold their credential: the variables `core/providers/auth_load.zig` reads
/// for them.
const builtin_provider_keys = [_]struct { provider: []const u8, vars: []const []const u8 }{
    .{ .provider = "anthropic", .vars = &[_][]const u8{ "ANTHROPIC_API_KEY", "ANTHROPIC_OAUTH_TOKEN" } },
    .{ .provider = "openai", .vars = &[_][]const u8{"OPENAI_API_KEY"} },
    .{ .provider = "google", .vars = &[_][]const u8{ "GOOGLE_API_KEY", "GEMINI_API_KEY" } },
};

/// The built-in providers pz has a credential for: the environment holds
/// their key, or pz's own credential store does.
///
/// `stored` names the providers pz has a stored credential for. The result is
/// a fresh slice the caller frees; the names are the provider names, so the
/// caller can hand them to `Availability.builtin_providers`.
pub fn credentialedBuiltinProviders(
    alloc: std.mem.Allocator,
    env: models_json.EnvLookup,
    stored: []const []const u8,
) Error![][]const u8 {
    // The count is known before the slice is written, so the slice is
    // allocated once and the number of allocation points does not follow the
    // heap layout.
    var count: usize = 0;
    for (builtin_provider_keys) |entry| {
        if (hasBuiltinCredential(entry, env, stored)) count += 1;
    }
    const out = try alloc.alloc([]const u8, count);
    errdefer alloc.free(out);
    var next: usize = 0;
    for (builtin_provider_keys) |entry| {
        if (!hasBuiltinCredential(entry, env, stored)) continue;
        out[next] = entry.provider;
        next += 1;
    }
    return out;
}

fn hasBuiltinCredential(
    entry: @TypeOf(builtin_provider_keys[0]),
    env: models_json.EnvLookup,
    stored: []const []const u8,
) bool {
    for (entry.vars) |name| {
        const value = env(name) orelse continue;
        if (std.mem.trim(u8, value, " \t").len == 0) continue;
        return true;
    }
    return nameAmong(stored, entry.provider);
}

fn nameAmong(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// pi's availability rule for one of pz's own built-in providers: the
/// environment holds the provider's key variable, or the caller named the
/// provider as credentialed (a key in pz's store, or the prepared route,
/// whose credential never reaches the environment).
///
/// The environment is read here, not only in `credentialedBuiltinProviders`:
/// `Availability.env` is the built-in providers' key lookup, and a caller that
/// hands over the store's names alone must get the same listing. The check
/// allocates nothing, so the listing still asks for the same blocks on every
/// heap layout.
fn builtinProviderAvailable(name: []const u8, avail: Availability) bool {
    if (nameAmong(avail.builtin_providers, name)) return true;
    for (builtin_provider_keys) |entry| {
        if (std.mem.eql(u8, entry.provider, name)) return hasBuiltinCredential(entry, avail.env, &.{});
    }
    // A provider outside the key table is listed only when the caller says it
    // has a credential: pz does not know which variable would hold its key.
    return false;
}

/// The rows of pi's `--list-models` table for a Pi-profile run: the models
/// pz can call.
///
/// The profile's providers come first, and only the ones pz has a credential
/// for. That is pi's availability rule, and it is the rule the model cycle and
/// the `/model` picker already read (`models_json.buildRegistryOpts` with
/// `configured_only`), so the listing, the picker and the cycle name the same
/// models. The catalogue models of pz's own built-in providers follow, for the
/// providers that have a credential.
///
/// No row carries a credential: the table has six columns (provider, model,
/// context, max-out, thinking, images), and a key is none of them.
pub fn availablePiRows(
    alloc: std.mem.Allocator,
    reg: *const models_json.Registry,
    catalog: []const pi_builtin_catalog.Model,
    avail: Availability,
) Error![]Entry {
    // The rows are counted before they are written, and the count and the
    // write use the same rules, so the slice is allocated once and holds no
    // padding.
    var count: usize = 0;
    for (reg.models) |row| {
        if (profileRow(reg, row) == null or preparedRow(row, avail)) continue;
        count += 1;
    }
    if (avail.prepared_provider) |name| {
        if (reg.config) |cfg| {
            if (cfg.get(name)) |provider| count += provider.models.len;
        }
    }
    for (catalog) |model| {
        if (!builtinProviderAvailable(model.provider, avail)) continue;
        count += 1;
    }

    const rows = try alloc.alloc(Entry, count);
    errdefer alloc.free(rows);

    var next: usize = 0;
    for (reg.models) |row| {
        if (preparedRow(row, avail)) continue;
        const model = profileRow(reg, row) orelse continue;
        rows[next] = .{
            .provider = row.provider.?,
            .id = row.id,
            .name = row.name,
            .context_window = if (model.context_window == 0) null else model.context_window,
            .max_tokens = if (model.max_tokens == 0) null else model.max_tokens,
            .reasoning = model.reasoning,
            .images = model.modelSupports("image"),
        };
        next += 1;
    }
    if (avail.prepared_provider) |name| {
        if (reg.config) |cfg| {
            if (cfg.get(name)) |provider| {
                for (provider.models) |model| {
                    rows[next] = .{
                        .provider = provider.name,
                        .id = model.id,
                        .name = model.name,
                        .context_window = if (model.context_window == 0) null else model.context_window,
                        .max_tokens = if (model.max_tokens == 0) null else model.max_tokens,
                        .reasoning = model.reasoning,
                        .images = model.modelSupports("image"),
                    };
                    next += 1;
                }
            }
        }
    }
    for (catalog) |model| {
        if (!builtinProviderAvailable(model.provider, avail)) continue;
        rows[next] = .{
            .provider = model.provider,
            .id = model.id,
            .name = model.name,
            .context_window = if (model.context_window == 0) null else model.context_window,
            .max_tokens = if (model.max_tokens == 0) null else model.max_tokens,
            .reasoning = model.reasoning,
            .images = model.images,
        };
        next += 1;
    }
    return rows;
}

/// True for a registry row of the prepared provider. Its models are written
/// from the prepared config, once: a credential for it in `auth.json` puts the
/// same rows in the registry, and Pi lists them once.
fn preparedRow(row: models_json.ModelEntry, avail: Availability) bool {
    const name = avail.prepared_provider orelse return false;
    const provider = row.provider orelse return false;
    return std.mem.eql(u8, provider, name);
}

/// The model a registry row names, when the row is one of the profile's
/// models. A row without a provider is a built-in bare id, and a row whose
/// model the file does not carry has no details to show.
fn profileRow(reg: *const models_json.Registry, row: models_json.ModelEntry) ?models_json.Model {
    const provider = row.provider orelse return null;
    const cfg = reg.config orelse return null;
    return cfg.findModel(provider, row.id);
}

/// pi's `--list-models` table for a Pi-profile run: the models pz can call.
///
/// The config is consumed: the registry that holds it owns the rows, and the
/// caller owns the returned text.
pub fn renderAvailablePi(
    alloc: std.mem.Allocator,
    cfg: ?models_json.Config,
    catalog: []const pi_builtin_catalog.Model,
    avail: Availability,
    needle: ?[]const u8,
) Error![]u8 {
    var owned = cfg;
    errdefer if (owned) |*config| config.deinit();
    // pi's availability rule, the one the model cycle and the `/model` picker
    // already read: only the providers whose credentials are configured, and
    // no built-in bare ids.
    var reg = try models_json.buildRegistryOpts(alloc, .{ .providers = &.{}, .models = &.{} }, owned, null, .{
        .configured_only = true,
        .env = avail.env,
        // A provider whose credential pz holds is configured, the way pi's
        // auth check passes for a provider in `auth.json`.
        .credentialed = avail.credentialed,
    });
    // The registry owns the config now.
    owned = null;
    defer reg.deinit();
    const rows = try availablePiRows(alloc, &reg, catalog, avail);
    defer alloc.free(rows);
    return renderPi(alloc, rows, needle);
}

/// A token count the way pi writes it: `200K`, `1M`, `1.5M`, or the number
/// itself below a thousand. A count the row does not know is a dash.
fn formatTokens(buf: []u8, count: ?u32) []const u8 {
    const c = count orelse return "-";
    if (c >= 1_000_000) {
        const millions = @as(f64, @floatFromInt(c)) / 1_000_000.0;
        if (millions == @trunc(millions)) {
            return std.fmt.bufPrint(buf, "{d}M", .{@as(u64, @intFromFloat(millions))}) catch buf[0..0];
        }
        return std.fmt.bufPrint(buf, "{d:.1}M", .{millions}) catch buf[0..0];
    }
    if (c >= 1_000) {
        const thousands = @as(f64, @floatFromInt(c)) / 1_000.0;
        if (thousands == @trunc(thousands)) {
            return std.fmt.bufPrint(buf, "{d}K", .{@as(u64, @intFromFloat(thousands))}) catch buf[0..0];
        }
        return std.fmt.bufPrint(buf, "{d:.1}K", .{thousands}) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "{d}", .{c}) catch buf[0..0];
}

fn writePiTable(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    rows: []const Entry,
    needle: ?[]const u8,
) Error![]u8 {
    // The writer grows its buffer as it writes and hands the buffer over at
    // the end. A growth that succeeds in place asks for no block while a
    // refused growth asks for one, so the number of blocks the table asks
    // for would follow the heap layout, and an allocation-failure sweep over
    // a body that lists the models would reach a different number of failure
    // points each time. The writer grows through an allocator that never
    // grows a block in place, and the size is known up front, so the count
    // follows from the rows alone. The text belongs to `alloc` all the same.
    var grow = no_grow.NoGrow.init(alloc);
    const text_alloc = grow.allocator();
    if (rows.len == 0) {
        if (entries.len == 0) {
            var out: std.Io.Writer.Allocating = try .initCapacity(text_alloc, no_models_message.len);
            errdefer out.deinit();
            try out.writer.writeAll(no_models_message);
            return out.toOwnedSlice();
        }
        const raw = std.mem.trim(u8, needle orelse "", " \t\r\n");
        var out: std.Io.Writer.Allocating = try .initCapacity(text_alloc, no_match_prefix.len + raw.len + no_match_suffix.len);
        errdefer out.deinit();
        try out.writer.print("{s}{s}{s}", .{ no_match_prefix, raw, no_match_suffix });
        return out.toOwnedSlice();
    }

    // The widths are measured from the cells, not from the raw values: the
    // context and max-out columns are written in a shortened form.
    var provider_w = pi_headers[0].len;
    var model_w = pi_headers[1].len;
    var context_w = pi_headers[2].len;
    var max_out_w = pi_headers[3].len;
    var thinking_w = pi_headers[4].len;
    var images_w = pi_headers[5].len;
    for (rows) |row| {
        var ctx_buf: [16]u8 = undefined;
        var max_buf: [16]u8 = undefined;
        provider_w = @max(provider_w, row.provider.len);
        model_w = @max(model_w, row.id.len);
        context_w = @max(context_w, formatTokens(&ctx_buf, row.context_window).len);
        max_out_w = @max(max_out_w, formatTokens(&max_buf, row.max_tokens).len);
        thinking_w = @max(thinking_w, if (row.reasoning) @as(usize, 3) else @as(usize, 2));
        images_w = @max(images_w, if (row.images) @as(usize, 3) else @as(usize, 2));
    }

    // Exact capacity up front. The writer grows a block in place when it can,
    // and a failed resize changes the allocation count, so an
    // allocation-failure sweep sees a different sequence of failures on
    // different heap layouts. The cells are padded to the column widths and
    // the context and max-out columns are written in a shortened form, so the
    // size has to cover the widths, not only the cell text.
    var capacity: usize = provider_w + column_gap.len + 1; // provider cell, gap, newline
    capacity += model_w + column_gap.len + context_w + column_gap.len + max_out_w + column_gap.len;
    capacity += thinking_w + column_gap.len + pi_headers[5].len;
    for (rows) |row| {
        capacity += provider_w + column_gap.len + model_w + column_gap.len;
        capacity += context_w + column_gap.len + max_out_w + column_gap.len + thinking_w + column_gap.len;
        // The last column is written unpadded, so its own length is the size.
        capacity += (if (row.images) @as(usize, 3) else @as(usize, 2)) + 1;
    }

    var out: std.Io.Writer.Allocating = try .initCapacity(text_alloc, capacity);
    errdefer out.deinit();
    const w = &out.writer;

    try writeCell(w, pi_headers[0], provider_w);
    try w.writeAll(column_gap);
    try writeCell(w, pi_headers[1], model_w);
    try w.writeAll(column_gap);
    try writeCell(w, pi_headers[2], context_w);
    try w.writeAll(column_gap);
    try writeCell(w, pi_headers[3], max_out_w);
    try w.writeAll(column_gap);
    try writeCell(w, pi_headers[4], thinking_w);
    try w.writeAll(column_gap);
    try w.writeAll(pi_headers[5]);
    try w.writeByte('\n');

    for (rows) |row| {
        var ctx_buf: [16]u8 = undefined;
        var max_buf: [16]u8 = undefined;
        const ctx = formatTokens(&ctx_buf, row.context_window);
        const max = formatTokens(&max_buf, row.max_tokens);
        try writeCell(w, row.provider, provider_w);
        try w.writeAll(column_gap);
        try writeCell(w, row.id, model_w);
        try w.writeAll(column_gap);
        try writeCell(w, ctx, context_w);
        try w.writeAll(column_gap);
        try writeCell(w, max, max_out_w);
        try w.writeAll(column_gap);
        try writeCell(w, if (row.reasoning) "yes" else "no", thinking_w);
        try w.writeAll(column_gap);
        try w.writeAll(if (row.images) "yes" else "no");
        try w.writeByte('\n');
    }
    return out.toOwnedSlice();
}

fn writeCell(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    try w.writeAll(text);
    var pad = width - text.len;
    while (pad > 0) : (pad -= 1) try w.writeByte(' ');
}

// --- tests -----------------------------------------------------------------

const sample = [_]Entry{
    .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .name = "Claude Sonnet 4.5" },
    .{ .provider = "anthropic", .id = "claude-opus-4-1", .name = "Claude Opus 4.1" },
    .{ .provider = "openai", .id = "gpt-4o", .name = "GPT-4o" },
    .{ .provider = "openai", .id = "gpt-4o-mini", .name = "GPT-4o mini" },
    .{ .provider = "ollama", .id = "llama3:8b", .name = "" },
};

/// Same registry as `sample`, deliberately not in id order: `opus` follows
/// `sonnet` here, so any accidental sort shows up in the golden tables.
const expected_sample_table =
    \\PROVIDER   ID                 NAME
    \\anthropic  claude-sonnet-4-5  Claude Sonnet 4.5
    \\anthropic  claude-opus-4-1    Claude Opus 4.1
    \\openai     gpt-4o             GPT-4o
    \\openai     gpt-4o-mini        GPT-4o mini
    \\ollama     llama3:8b
    \\
;

fn expectRender(entries: []const Entry, needle: ?[]const u8, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    const text = try render(alloc, entries, needle);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "a null or blank needle lists every entry in registry order" {
    try expectRender(&sample, null, expected_sample_table);
    try expectRender(&sample, "", expected_sample_table);
    try expectRender(&sample, "   \t\r\n", expected_sample_table);
}

test "pi's six-column table carries the context, the cap, the thinking flag and the images flag" {
    const alloc = std.testing.allocator;
    const rows = [_]Entry{
        .{ .provider = "anthropic", .id = "claude-opus-4-1", .name = "Claude Opus 4.1", .context_window = 200_000, .max_tokens = 32_000, .reasoning = true, .images = true },
        .{ .provider = "openai", .id = "gpt-4o", .name = "GPT-4o", .context_window = 128_000 },
    };
    const text = try renderPi(alloc, &rows, null);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        \\PROVIDER   MODEL            CONTEXT  MAX-OUT  THINKING  IMAGES
        \\anthropic  claude-opus-4-1  200K     32K      yes       yes
        \\openai     gpt-4o           128K     -        no        no
        \\
    , text);
}

test "pi's six-column table never leaves trailing spaces and ends every line" {
    const alloc = std.testing.allocator;
    const rows = [_]Entry{
        .{ .provider = "a", .id = "b", .name = "", .context_window = 1_000_000 },
        .{ .provider = "longer", .id = "x", .name = "", .max_tokens = 1500 },
    };
    const text = try renderPi(alloc, &rows, null);
    defer alloc.free(text);
    try std.testing.expect(std.mem.endsWith(u8, text, "\n"));
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(line[line.len - 1] != ' ');
    }
    // A million tokens is written the way pi writes them.
    try std.testing.expect(std.mem.indexOf(u8, text, "1M") != null);
    // A count the row does not know is a dash.
    try std.testing.expect(std.mem.indexOf(u8, text, "  -  ") != null);
}

test "pi's six-column table is sorted by provider and then by id" {
    const alloc = std.testing.allocator;
    const rows = [_]Entry{
        .{ .provider = "openai", .id = "gpt-4o", .name = "" },
        .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .name = "" },
        .{ .provider = "anthropic", .id = "claude-opus-4-1", .name = "" },
    };
    const text = try renderPi(alloc, &rows, null);
    defer alloc.free(text);
    const opus = std.mem.indexOf(u8, text, "claude-opus-4-1").?;
    const sonnet = std.mem.indexOf(u8, text, "claude-sonnet-4-5").?;
    const gpt = std.mem.indexOf(u8, text, "gpt-4o").?;
    try std.testing.expect(opus < sonnet);
    try std.testing.expect(sonnet < gpt);
}

test "pi's six-column table filters rows the same way the three-column one does" {
    const alloc = std.testing.allocator;
    const text = try renderPi(alloc, &sample, "openai");
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "gpt-4o") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "claude") == null);
    // A needle that matches nothing says so.
    const none = try renderPi(alloc, &sample, "definitely-not-a-model");
    defer alloc.free(none);
    try std.testing.expectEqualStrings("No models match \"definitely-not-a-model\".\n", none);
}

test "token counts are written the way pi writes them" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("200K", formatTokens(&buf, 200_000));
    try std.testing.expectEqualStrings("1M", formatTokens(&buf, 1_000_000));
    try std.testing.expectEqualStrings("1.5M", formatTokens(&buf, 1_500_000));
    try std.testing.expectEqualStrings("128K", formatTokens(&buf, 128_000));
    try std.testing.expectEqualStrings("1.5K", formatTokens(&buf, 1500));
    try std.testing.expectEqualStrings("512", formatTokens(&buf, 512));
    try std.testing.expectEqualStrings("-", formatTokens(&buf, null));
}

test "columns pad to the widest cell and never leave trailing spaces" {
    const alloc = std.testing.allocator;
    const text = try render(alloc, &sample, null);
    defer alloc.free(text);

    // The header and every row are newline-terminated, so the caller can
    // write the slice verbatim.
    try std.testing.expect(std.mem.endsWith(u8, text, "\n"));
    try std.testing.expectEqualStrings(expected_sample_table, text);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(line[line.len - 1] != ' ');
    }
}

test "the name column is dropped when no entry carries a name" {
    const bare = [_]Entry{
        .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .name = "" },
        .{ .provider = "openai", .id = "gpt-4o", .name = "" },
    };
    try expectRender(&bare, null,
        \\PROVIDER   ID
        \\anthropic  claude-sonnet-4-5
        \\openai     gpt-4o
        \\
    );
}

test "a needle filters rows but keeps registry order" {
    // By provider name: an unqualified needle also searches the provider.
    try expectRender(&sample, "openai",
        \\PROVIDER  ID           NAME
        \\openai    gpt-4o       GPT-4o
        \\openai    gpt-4o-mini  GPT-4o mini
        \\
    );

    // By id, case-insensitively, keeping the registry's own order.
    try expectRender(&sample, "SONNET",
        \\PROVIDER   ID                 NAME
        \\anthropic  claude-sonnet-4-5  Claude Sonnet 4.5
        \\
    );

    // A provider-qualified glob is a hard filter.
    try expectRender(&sample, "anthropic/claude-o*",
        \\PROVIDER   ID               NAME
        \\anthropic  claude-opus-4-1  Claude Opus 4.1
        \\
    );

    // The registry order is kept even though the ids sort the other way.
    try expectRender(&sample, "claude",
        \\PROVIDER   ID                 NAME
        \\anthropic  claude-sonnet-4-5  Claude Sonnet 4.5
        \\anthropic  claude-opus-4-1    Claude Opus 4.1
        \\
    );
}

test "a thinking suffix on the needle matches like the bare id" {
    const alloc = std.testing.allocator;
    const bare = try render(alloc, &sample, "gpt-4o");
    defer alloc.free(bare);
    const suffixed = try render(alloc, &sample, "gpt-4o:high");
    defer alloc.free(suffixed);
    try std.testing.expectEqualStrings(bare, suffixed);
}

test "a needle that matches nothing says so, and names the needle" {
    try expectRender(&sample, "mistral-large", "No models match \"mistral-large\".\n");
    // Trimmed, so the message repeats the needle the user typed, not its padding.
    try expectRender(&sample, "  gpt-5  ", "No models match \"gpt-5\".\n");
}

test "an empty registry reports it instead of printing an empty table" {
    try expectRender(&.{}, null, no_models_message);
    try expectRender(&.{}, "", no_models_message);
    // Even with a needle, "no models at all" is the real problem.
    try expectRender(&.{}, "gpt-4o", no_models_message);
}

test "a malformed needle is a hard error, never a silent full listing" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.EmptyPattern, render(alloc, &sample, "/"));
    try std.testing.expectError(error.EmptyPattern, render(alloc, &sample, "anthropic/"));
    try std.testing.expectError(error.EmptyPattern, render(alloc, &sample, ":high"));
    try std.testing.expectError(error.EmptyPattern, renderRanked(alloc, &sample, "claude/"));
}

test "ranked rendering puts the strongest match first" {
    const unsorted = [_]Entry{
        .{ .provider = "openai", .id = "gpt-4o-mini", .name = "GPT-4o mini" },
        .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .name = "Claude Sonnet 4.5" },
        .{ .provider = "openai", .id = "gpt-4o", .name = "GPT-4o" },
    };

    const alloc = std.testing.allocator;

    // Registry order puts the fuzzy hit first; ranking promotes the exact one.
    const listed = try render(alloc, &unsorted, "gpt-4o");
    defer alloc.free(listed);
    try std.testing.expectEqualStrings(
        \\PROVIDER  ID           NAME
        \\openai    gpt-4o-mini  GPT-4o mini
        \\openai    gpt-4o       GPT-4o
        \\
    , listed);

    const ranked = try renderRanked(alloc, &unsorted, "gpt-4o");
    defer alloc.free(ranked);
    try std.testing.expectEqualStrings(
        \\PROVIDER  ID           NAME
        \\openai    gpt-4o       GPT-4o
        \\openai    gpt-4o-mini  GPT-4o mini
        \\
    , ranked);
}

test "ranking is stable and agrees with the registry when nothing is filtered" {
    const alloc = std.testing.allocator;
    const listed = try render(alloc, &sample, null);
    defer alloc.free(listed);
    const ranked = try renderRanked(alloc, &sample, null);
    defer alloc.free(ranked);
    try std.testing.expectEqualStrings(listed, ranked);

    // Same rank for every hit means registry order, run after run.
    const first = try renderRanked(alloc, &sample, "gpt*");
    defer alloc.free(first);
    for (0..4) |_| {
        const again = try renderRanked(alloc, &sample, "gpt*");
        defer alloc.free(again);
        try std.testing.expectEqualStrings(first, again);
    }
}

test "filters hand back whole rows, names included" {
    const alloc = std.testing.allocator;

    const kept = try filterRegistryOrder(alloc, &sample, "ollama");
    defer alloc.free(kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("llama3:8b", kept[0].id);
    try std.testing.expectEqualStrings("ollama", kept[0].provider);

    const ranked = try filterRankOrder(alloc, &sample, "ollama");
    defer alloc.free(ranked);
    try std.testing.expectEqual(@as(usize, 1), ranked.len);
    try std.testing.expectEqualStrings("llama3:8b", ranked[0].id);

    const none = try filterRegistryOrder(alloc, &sample, "nothing-here");
    defer alloc.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const all = try filterRegistryOrder(alloc, &sample, null);
    defer alloc.free(all);
    try std.testing.expectEqual(@as(usize, sample.len), all.len);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", all[0].id);

    try std.testing.expectError(error.EmptyPattern, filterRegistryOrder(alloc, &sample, "/"));
    try std.testing.expectError(error.EmptyPattern, filterRankOrder(alloc, &sample, "/"));
}

// --- the availability rule --------------------------------------------------

/// An environment with nothing in it: no provider has a key.
fn emptyEnv(name: []const u8) ?[]const u8 {
    _ = name;
    return null;
}

/// An environment with one key in it.
fn anthropicEnv(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "ANTHROPIC_API_KEY")) return "sk-test";
    return null;
}

/// No built-in catalogue: the listing holds the profile's models only.
const no_builtins: []const pi_builtin_catalog.Model = &.{};

/// The providers pz has a stored credential for, in the shape the rule reads.
const stored_openai: []const []const u8 = &[_][]const u8{"openai"};

/// A profile with one provider that has a credential and one that has none.
const availability_profile =
    \\{"providers":{
    \\ "stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"not-needed",
    \\   "models":[{"id":"stub-1","name":"Stub 1","contextWindow":128000,"maxTokens":8192,"reasoning":true}]},
    \\ "noauth":{"baseUrl":"http://127.0.0.1:2/v1","api":"openai-completions",
    \\   "models":[{"id":"noauth-1","name":"No Auth 1"}]}}}
;

test "PI140-P15-available-rows" {
    // The models pz can call: the credentialed provider's models, and not the
    // provider without a credential.
    const alloc = std.testing.allocator;
    const cfg = try models_json.parse(alloc, availability_profile);
    const text = try renderAvailablePi(alloc, cfg, no_builtins, .{ .env = &emptyEnv }, null);
    defer alloc.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "stub-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "noauth") == null);
    // pi's table: the provider, the model, the context, the cap and the two
    // flags.
    try std.testing.expect(std.mem.indexOf(u8, text, "PROVIDER") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "MODEL") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "CONTEXT") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "MAX-OUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "THINKING") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "IMAGES") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "128K") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "8.2K") != null);
    // The credential itself is never printed.
    try std.testing.expect(std.mem.indexOf(u8, text, "not-needed") == null);
}

test "PI140-P15-search-matches-the-available-set" {
    // The search runs against the models pz can call, so a needle that names
    // only a model of a provider without a credential matches nothing.
    const alloc = std.testing.allocator;
    const cfg = try models_json.parse(alloc, availability_profile);
    const text = try renderAvailablePi(alloc, cfg, no_builtins, .{ .env = &emptyEnv }, "stub");
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "stub-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "noauth") == null);

    const none = try renderAvailablePi(alloc, try models_json.parse(alloc, availability_profile), no_builtins, .{ .env = &emptyEnv }, "noauth");
    defer alloc.free(none);
    // The row is what is gone: the no-match line names the needle the user
    // typed, and the needle here is the unavailable provider's own name.
    try std.testing.expect(std.mem.indexOf(u8, none, "noauth-1") == null);
    try std.testing.expect(std.mem.indexOf(u8, none, "PROVIDER") == null);
    try std.testing.expect(std.mem.indexOf(u8, none, "No models match") != null);
}

test "PI140-P15-builtin-credential" {
    // The built-in providers pz can reach: the environment holds their key,
    // or pz's own store does.
    const alloc = std.testing.allocator;
    const none = try credentialedBuiltinProviders(alloc, &emptyEnv, &.{});
    defer alloc.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const with_key = try credentialedBuiltinProviders(alloc, &anthropicEnv, &.{});
    defer alloc.free(with_key);
    try std.testing.expectEqual(@as(usize, 1), with_key.len);
    try std.testing.expectEqualStrings("anthropic", with_key[0]);

    const with_store = try credentialedBuiltinProviders(alloc, &emptyEnv, stored_openai);
    defer alloc.free(with_store);
    try std.testing.expectEqual(@as(usize, 1), with_store.len);
    try std.testing.expectEqualStrings("openai", with_store[0]);
}

test "PI140-P15-builtin-models-are-listed" {
    // The catalogue models of a built-in provider that has a credential are
    // listed with the profile's, and the ones without are not.
    const alloc = std.testing.allocator;
    const ids = [_]pi_builtin_catalog.Model{
        .{ .provider = "anthropic", .id = "claude-opus-4", .context_window = 200_000, .reasoning = true, .images = true },
        .{ .provider = "openai", .id = "gpt-4o", .context_window = 128_000 },
    };
    const cfg = try models_json.parse(alloc, availability_profile);
    const text = try renderAvailablePi(alloc, cfg, &ids, .{ .env = &anthropicEnv }, null);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "stub-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "claude-opus-4") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "gpt-4o") == null);
}

test "PI-ORDER pi's six-column table orders providers and ids the way localeCompare does" {
    // Pi's order on the owner's Hub catalog: symbols before digits, digits
    // before letters, letters case-blind; `_` before `-` in a provider name.
    const alloc = std.testing.allocator;
    const rows = [_]Entry{
        .{ .provider = "my-lab", .id = "m1", .name = "" },
        .{ .provider = "hub", .id = "BAAI/bge-base-en-v1.5", .name = "" },
        .{ .provider = "hub", .id = "01-ai/yi-large", .name = "" },
        .{ .provider = "hub", .id = "AiHubmix-Phi-4-mini-reasoning", .name = "" },
        .{ .provider = "hub", .id = "~anthropic/claude-fable-latest", .name = "" },
        .{ .provider = "hub", .id = "@cf/meta/llama-3.1-8b-instruct", .name = "" },
        .{ .provider = "hub", .id = "@cf/meta/llama-3.1-70b-instruct", .name = "" },
        .{ .provider = "my_lab", .id = "m2", .name = "" },
    };
    const text = try renderPi(alloc, &rows, null);
    defer alloc.free(text);
    const want = [_][]const u8{
        "@cf/meta/llama-3.1-70b-instruct",
        "@cf/meta/llama-3.1-8b-instruct",
        "~anthropic/claude-fable-latest",
        "01-ai/yi-large",
        "AiHubmix-Phi-4-mini-reasoning",
        "BAAI/bge-base-en-v1.5",
        "m2",
        "m1",
    };
    var last: usize = 0;
    for (want) |id| {
        const at = std.mem.indexOf(u8, text, id).?;
        try std.testing.expect(at > last);
        last = at;
    }
}
