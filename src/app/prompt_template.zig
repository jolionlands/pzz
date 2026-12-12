//! Prompt templates: markdown files with `$1`/`$@` arguments.
//!
//! A template is a markdown file with optional frontmatter. The body is the
//! text that is sent to the model, with the argument placeholders still in
//! it. The file's name (without its extension) is the command the template is
//! exposed as, so `review.md` is the `/review` command.
//!
//! The placeholders are the ones pi uses:
//!
//!   * `$0`, `$1`, `$10`, ... match entire digit runs (`$0` is empty),
//!   * `$@` and `$ARGUMENTS` are all the arguments, joined by a space,
//!   * `${1:-fallback}` is a positional argument with a fallback,
//!   * `${@:-fallback}` and `${ARGUMENTS:-fallback}` default the joined arguments,
//!   * `${@:2}` and `${@:2:3}` are a slice of the arguments, counted from 1,
//! Unsupported placeholder forms remain literal, including `${1}` and `${@}`.
//! Replacement is single-pass; `$$` has no escape meaning.
//!
//! Pi 1.4.0 changed two things this module follows: a load returns
//! `{ templates, diagnostics }` and reports a template file it cannot read or
//! parse as a `{ type: "warning", message, path }` diagnostic instead of
//! failing (`core/prompt-templates.js`), and `parseCommandArgs` keeps a quoted
//! empty string as an argument through its `hasToken` flag.
//!
//! Oracle: installed @earendil-works/pi-coding-agent 0.85.1, 2026-10-21.
//! dist/core/prompt-templates.js SHA256
//! 56b22efe9df05569f142a5dc37f6091e527338ce3ebd80979faccaf6756751a6
//! dist/utils/frontmatter.js SHA256
//! 3e1a0e99ecc419748d87202a342dd315160764cf8588551cefcf780208165da5
//! dist/utils/text.js SHA256
//! e5520be5740ddb7d67ebd09ef33ea2aee2e360925593ad3a7842b6534304a0f3
//! node_modules/yaml/dist/schema/core/float.js SHA256
//! 139e3964f0e626ad3741500faf51d855ff98eafa2d9e7523cac06260e4515382
//! YAML supports flat scalar mappings only. Unsupported YAML reports an error;
//! collections, nesting, block scalars, anchors, tags and directives need a YAML
//! dependency before they can be accepted. Native trust and path policy apply.
//! Files must contain valid UTF-8. Description clipping counts JS UTF-16 units;
//! a clipped lone high surrogate uses U+FFFD in native UTF-8 output.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const no_grow = @import("../core/no_grow.zig");

/// The errors a template file can raise while it is read and parsed.
///
/// Pi 1.4.0 does not let any of them escape the loader: a file it cannot read
/// or parse becomes a warning diagnostic and the load carries on, so only
/// `OutOfMemory` is fatal to a load. They are named here because the
/// diagnostic's message is built from them.
pub const Error = error{
    /// Malformed frontmatter.
    InvalidTemplateFile,
    UnsupportedTemplateFrontmatter,
    InvalidTemplateEncoding,
    OutOfMemory,
};

/// The maximum size of a template file.
pub const max_file_bytes: usize = 256 * 1024;

/// One prompt template.
pub const Template = struct {
    /// Owned file path for resource discovery, empty for inline templates.
    path: []const u8 = "",
    /// A body preview is useful locally but must not become RPC metadata.
    description_from_body: bool = false,
    /// The command name: the file's name without its extension.
    name: []const u8,
    /// Metadata description, or the first nonempty body line clipped to 60 units.
    description: []const u8,
    /// The argument hint from the frontmatter, empty when it has none.
    argument_hint: []const u8,
    /// The template body, with the placeholders still in it.
    body: []const u8,
};

/// Free a template and the strings it owns.
pub fn freeTemplate(alloc: std.mem.Allocator, t: Template) void {
    if (t.path.len > 0) alloc.free(t.path);
    alloc.free(t.name);
    if (t.description.len > 0) alloc.free(t.description);
    if (t.argument_hint.len > 0) alloc.free(t.argument_hint);
    if (t.body.len > 0) alloc.free(t.body);
}

/// Free a list of templates.
pub fn freeTemplates(alloc: std.mem.Allocator, templates: []Template) void {
    for (templates) |t| freeTemplate(alloc, t);
    alloc.free(templates);
}

/// How bad a template diagnostic is.
///
/// Pi's `core/prompt-templates.js` reports a template file it cannot read or
/// parse as `{ type: "warning", message, path }`; a warning is the only level
/// this loader produces, and `error` keeps the shape of Pi's `type` field for
/// the renderer that lists resources at startup.
pub const Level = enum { warning, @"error" };

/// A problem the template loader met, in Pi's `{type, message, path}` shape.
pub const Diagnostic = struct {
    /// Pi's `type`: a template file that does not load is a warning.
    level: Level = .warning,
    /// What went wrong, for the resource listing to print. Owned.
    message: []const u8 = "",
    /// The template file the problem is about. Owned.
    path: []const u8 = "",
};

/// Free a diagnostic and the strings it owns.
pub fn freeDiagnostic(alloc: std.mem.Allocator, d: Diagnostic) void {
    if (d.message.len > 0) alloc.free(d.message);
    if (d.path.len > 0) alloc.free(d.path);
}

/// Free a list of diagnostics.
pub fn freeDiagnostics(alloc: std.mem.Allocator, diagnostics: []Diagnostic) void {
    for (diagnostics) |d| freeDiagnostic(alloc, d);
    alloc.free(diagnostics);
}

/// What a load found: the templates it read and the problems it met.
///
/// Pi 1.4.0's `loadPromptTemplates` returns `{ templates, diagnostics }` so
/// that one unreadable template cannot hide the rest; a load only fails on
/// running out of memory.
pub const Loaded = struct {
    /// The templates that loaded, in discovery order.
    templates: []Template = &.{},
    /// The problems the load reported, in the order it met them.
    diagnostics: []Diagnostic = &.{},

    pub fn deinit(self: *Loaded, alloc: std.mem.Allocator) void {
        freeTemplates(alloc, self.templates);
        freeDiagnostics(alloc, self.diagnostics);
        self.* = .{};
    }
};

/// What a load does with a template file it cannot read or parse.
pub const Policy = enum {
    /// Pi 1.4.0 (`core/prompt-templates.js`): a file that does not load is a
    /// warning diagnostic, and the templates that did load are the run's
    /// commands. A `--pi-profile` run follows Pi.
    warn,
    /// pz's native mode: a template the user expects must not go missing in
    /// silence, so the file's error fails the load.
    fail,
};

/// Names in byte order, the order libuv's `uv_fs_scandir` gives a POSIX
/// `readdirSync` listing. Windows lists in NTFS order on both sides.
fn nameLess(_: void, x: []u8, y: []u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// The accumulator one load fills.
///
/// The templates, the diagnostics and the names of a directory listing all grow
/// through a `NoGrow` wrapper, for the reason the load bodies used to explain
/// one by one: a growth that succeeds in place asks for no block while a
/// refused growth asks for one, so the number of blocks the load asks for would
/// follow the heap layout and an allocation-failure sweep would reach a
/// different number of failure points each time. The wrapper lives in
/// this struct and the allocator is taken from `self` on every use, so the
/// handle never outlives the wrapper. The templates and the diagnostics belong
/// to `alloc` all the same.
const Load = struct {
    /// Owns the templates and the diagnostics and their strings.
    alloc: std.mem.Allocator,
    /// What a file that does not load does to the load.
    policy: Policy,
    /// Declines in-place growth of the two lists. Never hand its allocator out.
    grow: no_grow.NoGrow,
    templates: std.ArrayListUnmanaged(Template) = .empty,
    diagnostics: std.ArrayListUnmanaged(Diagnostic) = .empty,

    fn init(alloc: std.mem.Allocator, policy: Policy) Load {
        return .{ .alloc = alloc, .policy = policy, .grow = no_grow.NoGrow.init(alloc) };
    }

    fn listAllocator(self: *Load) std.mem.Allocator {
        return self.grow.allocator();
    }

    fn deinit(self: *Load) void {
        for (self.templates.items) |t| freeTemplate(self.alloc, t);
        self.templates.deinit(self.listAllocator());
        for (self.diagnostics.items) |d| freeDiagnostic(self.alloc, d);
        self.diagnostics.deinit(self.listAllocator());
    }

    /// Report a file the loader could not read or parse.
    ///
    /// Under `Policy.warn` the file becomes a diagnostic and the load carries
    /// on, so the only error that leaves here is running out of memory: `what`
    /// is Pi's own fallback sentence for the failure (`"failed to read prompt
    /// template file"` / `"... to parse ..."`) and the Zig error name follows
    /// it, where Pi appends the message of the thrown JavaScript error. Under
    /// `Policy.fail` the file's error is the error of the load.
    ///
    /// The message is formatted into one exactly sized block: `allocPrint`
    /// grows a writer buffer in place, and the block a load asks for would then
    /// follow the heap layout (see `Load`).
    fn report(self: *Load, path: []const u8, what: []const u8, err: anyerror) !void {
        if (self.policy == .fail) return err;
        const name = @errorName(err);
        const message = try self.alloc.alloc(u8, what.len + 2 + name.len);
        errdefer self.alloc.free(message);
        _ = std.fmt.bufPrint(message, "{s}: {s}", .{ what, name }) catch unreachable;
        const owned_path = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_path);
        try self.diagnostics.append(self.listAllocator(), .{ .message = message, .path = owned_path });
    }

    fn add(self: *Load, t: Template) !void {
        errdefer freeTemplate(self.alloc, t);
        try self.templates.append(self.listAllocator(), t);
    }

    /// A path a caller named: a directory of templates or one template file.
    /// A path that is not there is passed over in silence, as in Pi.
    fn namedPath(self: *Load, path: []const u8) !void {
        const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.BadPathName => return,
            // Pi's `loadPromptTemplates` reports a path it cannot stat as a
            // warning and carries on with the next one.
            else => return self.report(path, "failed to read prompt template path", err),
        };
        if (stat.kind == .directory) return self.directory(path);
        // A file the user named is a template they expect to use. A native-mode
        // run refuses one that holds none, as it always did.
        const named = try self.templateFile(path) orelse {
            if (self.policy == .fail) return error.InvalidTemplateFile;
            return;
        };
        try self.add(named);
    }

    /// Every `.md` file of a directory.
    ///
    /// A directory that cannot be listed contributes nothing, without a
    /// diagnostic: Pi's `loadTemplatesFromDir` returns its partial result from
    /// its `catch` the same way. A file inside it that fails is a warning under
    /// `Policy.warn` and the load's error under `Policy.fail`.
    ///
    /// The files come in `readdirSync` order: Pi pushes them in the order
    /// `loadTemplatesFromDir` lists them (`core/prompt-templates.js:142`) and
    /// nothing sorts the templates afterwards, and libuv's `uv_fs_scandir`
    /// sorts a POSIX listing with `strcmp`, so off Windows that order is byte
    /// order; Windows lists in NTFS order on both sides and is left alone.
    fn directory(self: *Load, dir_path: []const u8) !void {
        var dir = std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => switch (self.policy) {
                .warn => return,
                .fail => return err,
            },
        };
        defer dir.close(iog.get());

        // An iterator's name is only valid until its next entry, so a listing
        // that is to be sorted has to be copied before the sort.
        var names: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (names.items) |name| self.alloc.free(name);
            names.deinit(self.listAllocator());
        }
        var iter = dir.iterate();
        while (iter.next(iog.get()) catch |err| switch (self.policy) {
            .warn => return,
            .fail => return err,
        }) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
            const name = try self.alloc.dupe(u8, entry.name);
            names.append(self.listAllocator(), name) catch |err| {
                self.alloc.free(name);
                return err;
            };
        }
        if (builtin.os.tag != .windows) std.mem.sort([]u8, names.items, {}, nameLess);

        for (names.items) |name| {
            const full = try std.fmt.allocPrint(self.alloc, "{s}{c}{s}", .{ dir_path, std.fs.path.sep, name });
            defer self.alloc.free(full);
            if (try self.templateFile(full)) |t| try self.add(t);
        }
    }

    /// Load one template file. Null when it holds no template: the path is
    /// gone, or the file could not be read or parsed and the load's policy
    /// reported it.
    fn templateFile(self: *Load, path: []const u8) !?Template {
        const file = std.Io.Dir.openFileAbsolute(iog.get(), path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => {
                try self.report(path, "failed to read prompt template file", err);
                return null;
            },
        };
        defer file.close(iog.get());

        var read_buf: [8192]u8 = undefined;
        var reader = file.reader(iog.get(), &read_buf);
        var read_grow = no_grow.NoGrow.init(self.alloc);
        const raw = reader.interface.allocRemaining(read_grow.allocator(), .limited(max_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A file over the read bound, or one the process may not read.
            else => {
                try self.report(path, "failed to read prompt template file", err);
                return null;
            },
        };
        defer self.alloc.free(raw);

        // Every Markdown file is a template, with or without frontmatter.
        const maybe = parseTemplate(self.alloc, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try self.report(path, "failed to parse prompt template file", err);
                return null;
            },
        };
        const parsed = maybe orelse return null;
        defer {
            if (parsed.description.len > 0) self.alloc.free(parsed.description);
            if (parsed.argument_hint.len > 0) self.alloc.free(parsed.argument_hint);
            if (parsed.body.len > 0) self.alloc.free(parsed.body);
        }

        const name = try self.alloc.dupe(u8, basenameOf(path));
        errdefer self.alloc.free(name);
        const description = if (parsed.description.len > 0)
            try self.alloc.dupe(u8, parsed.description)
        else
            try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(description);
        const argument_hint = if (parsed.argument_hint.len > 0)
            try self.alloc.dupe(u8, parsed.argument_hint)
        else
            try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(argument_hint);
        const body = try self.alloc.dupe(u8, parsed.body);
        errdefer self.alloc.free(body);

        return Template{
            .path = try self.alloc.dupe(u8, path),
            .name = name,
            .description = description,
            .description_from_body = parsed.description_from_body,
            .argument_hint = argument_hint,
            .body = body,
        };
    }

    /// Hand the two lists to the caller. The accumulator owns nothing after.
    fn finish(self: *Load) !Loaded {
        const templates = try self.templates.toOwnedSlice(self.listAllocator());
        errdefer freeTemplates(self.alloc, templates);
        const diagnostics = try self.diagnostics.toOwnedSlice(self.listAllocator());
        return .{ .templates = templates, .diagnostics = diagnostics };
    }
};

/// Load the templates in `paths`.
///
/// A path is a template file or a directory of Markdown template files.
/// Missing paths are skipped; under `Policy.warn` a file that cannot be read
/// or parsed becomes a warning diagnostic and the load carries on, the way Pi
/// 1.4.0 does, while `Policy.fail` fails the load with the file's error.
pub fn loadPaths(alloc: std.mem.Allocator, paths: []const []const u8, policy: Policy) !Loaded {
    var load = Load.init(alloc, policy);
    errdefer load.deinit();
    for (paths) |path| try load.namedPath(path);
    return load.finish();
}

/// The parsed parts of a template file.
const ParsedTemplate = struct {
    description_from_body: bool,
    description: []const u8,
    argument_hint: []const u8,
    body: []const u8,
};

/// Parse Pi's BOM/newline/frontmatter extraction and flat scalar YAML metadata.
/// The optional return type is retained for the existing private call sites;
/// plaintext and an unclosed fence both produce a template.
fn parseTemplate(alloc: std.mem.Allocator, raw: []const u8) !?ParsedTemplate {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidTemplateEncoding;
    var normalized: std.ArrayListUnmanaged(u8) = .empty;
    defer normalized.deinit(alloc);
    var pos: usize = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) 3 else 0;
    while (pos < raw.len) : (pos += 1) {
        if (raw[pos] == '\r') {
            try normalized.append(alloc, '\n');
            if (pos + 1 < raw.len and raw[pos + 1] == '\n') pos += 1;
        } else try normalized.append(alloc, raw[pos]);
    }
    const content = normalized.items;
    var rest: []const u8 = content;
    var fm_block: []const u8 = "";
    if (std.mem.startsWith(u8, content, "---")) {
        if (std.mem.indexOfPos(u8, content, 3, "\n---")) |close| {
            fm_block = content[@min(4, close)..close];
            rest = trimJs(content[close + 4 ..]);
        }
    }

    var description: []const u8 = try alloc.dupe(u8, "");
    var argument_hint: []const u8 = try alloc.dupe(u8, "");
    errdefer {
        alloc.free(description);
        alloc.free(argument_hint);
    }
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    defer keys.deinit(alloc);
    var it = std.mem.splitScalar(u8, fm_block, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (line[0] == ' ' or line[0] == '\t') return error.UnsupportedTemplateFrontmatter;
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return error.UnsupportedTemplateFrontmatter;
        if (colon + 1 < trimmed.len and trimmed[colon + 1] != ' ' and trimmed[colon + 1] != '\t') return error.UnsupportedTemplateFrontmatter;
        const key = std.mem.trim(u8, trimmed[0..colon], " \t");
        if (key.len == 0) return error.InvalidTemplateFile;
        for (key) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.UnsupportedTemplateFrontmatter;
        const entry = try keys.getOrPut(alloc, key);
        if (entry.found_existing) return error.InvalidTemplateFile;
        const value = try yamlScalar(alloc, std.mem.trim(u8, trimmed[colon + 1 ..], " \t"));
        defer alloc.free(value);
        const target: ?*[]const u8 = if (std.mem.eql(u8, key, "description")) &description else if (std.mem.eql(u8, key, "argument-hint")) &argument_hint else null;
        if (target) |field| {
            const replacement = try alloc.dupe(u8, value);
            alloc.free(field.*);
            field.* = replacement;
        }
    }
    const body = try alloc.dupe(u8, rest);
    errdefer alloc.free(body);

    // A template with no description in its frontmatter takes the first
    // non-empty line of its body, the way pi does. The line is cut short, so
    // a long first line does not become a wall of text in the command list.
    const preview = description.len == 0;
    if (preview) {
        const fallback = firstLineOf(body);
        if (fallback.len > 0) {
            const described = try descriptionOf(alloc, fallback);
            alloc.free(description);
            description = described;
        }
    }

    return .{ .description = description, .description_from_body = preview, .argument_hint = argument_hint, .body = body };
}

/// JS slice(0, 60) counts UTF-16 units, rather than UTF-8 bytes or code points.
fn descriptionOf(alloc: std.mem.Allocator, line: []const u8) ![]u8 {
    var bytes: usize = 0;
    var units: usize = 0;
    var split_pair = false;
    while (bytes < line.len and units < 60) {
        // parseTemplate has validated the complete UTF-8 file.
        const len = std.unicode.utf8ByteSequenceLength(line[bytes]) catch return error.InvalidTemplateEncoding;
        const next_units: usize = if (len == 4) 2 else 1;
        if (units + next_units > 60) {
            split_pair = true;
            break;
        }
        bytes += len;
        units += next_units;
    }
    if (split_pair) return std.fmt.allocPrint(alloc, "{s}\xef\xbf\xbd...", .{line[0..bytes]});
    if (bytes < line.len) return std.fmt.allocPrint(alloc, "{s}...", .{line[0..bytes]});
    return alloc.dupe(u8, line);
}

/// The first line of `text` that holds something but spaces.
fn firstLineOf(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (trimJs(line).len > 0) return line;
    }
    return "";
}

fn yamlScalar(alloc: std.mem.Allocator, value: []const u8) ![]u8 {
    if (value.len == 0 or value[0] == '#') return alloc.dupe(u8, "");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (value[0] == '\'' or value[0] == '"') {
        const quote = value[0];
        var i: usize = 1;
        while (i < value.len) : (i += 1) {
            const ch = value[i];
            if (ch == quote) {
                if (quote == '\'' and i + 1 < value.len and value[i + 1] == '\'') {
                    try out.append(alloc, '\'');
                    i += 1;
                    continue;
                }
                const tail = std.mem.trim(u8, value[i + 1 ..], " \t");
                if (tail.len > 0 and (tail[0] != '#' or i + 1 == value.len or (value[i + 1] != ' ' and value[i + 1] != '\t'))) return error.InvalidTemplateFile;
                return out.toOwnedSlice(alloc);
            }
            if (quote == '"' and ch == '\\') {
                i += 1;
                if (i == value.len) return error.InvalidTemplateFile;
                const escaped: u8 = switch (value[i]) {
                    '0' => 0, 'a' => 7, 'b' => 8, 't', '\t' => '\t', 'n' => '\n', 'v' => 11, 'f' => 12, 'r' => '\r', 'e' => 27,
                    ' ', '"', '/', '\\' => value[i],
                    else => return error.UnsupportedTemplateFrontmatter,
                };
                try out.append(alloc, escaped);
            } else try out.append(alloc, ch);
        }
        return error.InvalidTemplateFile;
    }
    if (std.mem.indexOfScalar(u8, "[]{}|>&*!%@`", value[0]) != null or value[0] == '-' or value[0] == '?' or value[0] == ':') return error.UnsupportedTemplateFrontmatter;
    var end = value.len;
    for (value, 0..) |ch, i| {
        if (ch == '#' and i > 0 and (value[i - 1] == ' ' or value[i - 1] == '\t')) { end = i; break; }
        if (ch == ':' and (i + 1 == value.len or value[i + 1] == ' ' or value[i + 1] == '\t')) return error.UnsupportedTemplateFrontmatter;
    }
    const scalar = std.mem.trimEnd(u8, value[0..end], " \t");
    // Pi's metadata uses JS truthiness. False/null/zero use the body fallback;
    // truthy non-string metadata cannot fit Template's string contract.
    const empty = std.StaticStringMap(void).initComptime(.{ .{ "null", {} }, .{ "Null", {} }, .{ "NULL", {} }, .{ "~", {} }, .{ "false", {} }, .{ "False", {} }, .{ "FALSE", {} }, .{ "0", {} }, .{ "0.0", {} } });
    if (empty.has(scalar)) return alloc.dupe(u8, "");
    const non_string = std.StaticStringMap(void).initComptime(.{ .{ "true", {} }, .{ "True", {} }, .{ "TRUE", {} }, .{ ".inf", {} }, .{ ".Inf", {} }, .{ ".INF", {} }, .{ ".nan", {} }, .{ ".NaN", {} }, .{ ".NAN", {} } });
    if (std.ascii.isDigit(scalar[0]) or scalar[0] == '+' or non_string.has(scalar) or dotNumber(scalar)) return error.UnsupportedTemplateFrontmatter;
    return alloc.dupe(u8, scalar);
}

/// The unsigned dot-leading alternatives in YAML core's float/floatExp regexes.
/// Match the complete scalar so ordinary names such as .envfile remain strings.
fn dotNumber(scalar: []const u8) bool {
    if (scalar.len < 2 or scalar[0] != '.' or !std.ascii.isDigit(scalar[1])) return false;
    var pos = indexOfNonDigit(scalar, 1);
    if (pos == scalar.len) return true;
    if (scalar[pos] != 'e' and scalar[pos] != 'E') return false;
    pos += 1;
    if (pos < scalar.len and (scalar[pos] == '+' or scalar[pos] == '-')) pos += 1;
    return pos < scalar.len and indexOfNonDigit(scalar, pos) == scalar.len;
}

/// ECMAScript WhiteSpace + LineTerminator, matching /\s/ and String.trim().
fn jsSpaceLen(text: []const u8, i: usize) usize {
    if (i >= text.len) return 0;
    if (text[i] == ' ' or (text[i] >= 9 and text[i] <= 13)) return 1;
    const spaces = [_][]const u8{ "\xc2\xa0", "\xe1\x9a\x80", "\xe2\x80\x80", "\xe2\x80\x81", "\xe2\x80\x82", "\xe2\x80\x83", "\xe2\x80\x84", "\xe2\x80\x85", "\xe2\x80\x86", "\xe2\x80\x87", "\xe2\x80\x88", "\xe2\x80\x89", "\xe2\x80\x8a", "\xe2\x80\xa8", "\xe2\x80\xa9", "\xe2\x80\xaf", "\xe2\x81\x9f", "\xe3\x80\x80", "\xef\xbb\xbf" };
    for (spaces) |space| if (std.mem.startsWith(u8, text[i..], space)) return space.len;
    return 0;
}

fn trimJs(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const len = jsSpaceLen(text, start);
        if (len == 0) break;
        start += len;
    }
    var i = start;
    var end = start;
    while (i < text.len) {
        const len = jsSpaceLen(text, i);
        if (len > 0) i += len else { i += 1; end = i; }
    }
    return text[start..end];
}

/// The slash command a template is exposed as.
pub fn commandName(t: Template) []const u8 {
    return t.name;
}

/// The slash commands the templates are exposed as, `/name` for each.
///
/// The caller owns each name and the returned slice and frees both with `alloc.free`.
pub fn commandNamesAlloc(alloc: std.mem.Allocator, templates: []const Template) ![][]u8 {
    const out = try alloc.alloc([]u8, templates.len);
    errdefer alloc.free(out);
    var initialized: usize = 0;
    errdefer for (out[0..initialized]) |name| alloc.free(name);
    for (templates, 0..) |t, i| {
        out[i] = try std.fmt.allocPrint(alloc, "/{s}", .{t.name});
        initialized += 1;
    }
    return out;
}

/// The template with this command name, or null when there is none.
///
/// The name is the command without its slash: `review`.
pub fn findByName(templates: []const Template, name: []const u8) ?*const Template {
    for (templates) |*t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

/// The templates of this run: the ones the user prompt directory holds, the
/// ones the project prompt directory holds, and the ones named by path.
///
/// The user directory is `~/.pz/prompts`; the project directory is
/// `.pz/prompts` in the working directory. A project that is not trusted
/// contributes no template of its own. The templates of the user directory
/// come first, so a template there is the one a command of the same name
/// reaches, the way pi has it.
///
/// A template file that does not load follows `policy`: a Pi profile run
/// reports it as a warning diagnostic and skips it the way Pi 1.4.0 does, so
/// one broken template cannot take the run down with it, while native mode
/// still refuses it.
pub fn discover(
    alloc: std.mem.Allocator,
    home: ?[]const u8,
    project_trusted: ?bool,
    extra_paths: []const []const u8,
    policy: Policy,
) !Loaded {
    var load = Load.init(alloc, policy);
    errdefer load.deinit();

    if (home) |h| {
        if (h.len > 0) {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const prompt_dir = std.fmt.bufPrint(&path_buf, "{s}/.pz/prompts", .{h}) catch "";
            if (prompt_dir.len > 0) try load.directory(prompt_dir);
        }
    }

    if (project_trusted != false) {
        const cwd_path = iog.cwd().realPathFileAlloc(iog.get(), ".", alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        defer if (cwd_path) |p| alloc.free(p);
        if (cwd_path) |cwd| {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const prompt_dir = std.fmt.bufPrint(&path_buf, "{s}/.pz/prompts", .{cwd}) catch "";
            if (prompt_dir.len > 0) try load.directory(prompt_dir);
        }
    }

    for (extra_paths) |path| try load.namedPath(path);

    return load.finish();
}

/// The arguments of a command, split the way a shell would.
///
/// Quotes group text and are removed, and backslashes are literal. A quoted
/// empty string is an argument of its own: Pi 1.4.0 tracks whether a token has
/// started (`hasToken`), so a template can tell `/cmd ""` from `/cmd`. The
/// caller releases the result with freeCommandArgs.
pub fn parseCommandArgs(alloc: std.mem.Allocator, text: []const u8) ![][]u8 {
    var args: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (args.items) |a| alloc.free(a);
        args.deinit(alloc);
    }

    var current: std.ArrayListUnmanaged(u8) = .empty;
    defer current.deinit(alloc);
    var in_quote: ?u8 = null;
    // Pi's `hasToken`: a quote opens a token even when it holds nothing.
    var has_token = false;

    var pos: usize = 0;
    while (pos < text.len) : (pos += 1) {
        const ch = text[pos];
        if (in_quote) |q| {
            if (ch == q) {
                in_quote = null;
            } else {
                try current.append(alloc, ch);
            }
            continue;
        }
        if (ch == '"' or ch == '\'') {
            in_quote = ch;
            has_token = true;
            continue;
        }
        const space_len = jsSpaceLen(text, pos);
        if (space_len > 0) {
            if (has_token) {
                const arg = try current.toOwnedSlice(alloc);
                errdefer alloc.free(arg);
                try args.append(alloc, arg);
                has_token = false;
            }
            pos += space_len - 1;
            continue;
        }
        try current.append(alloc, ch);
        has_token = true;
    }
    if (has_token) {
        const arg = try current.toOwnedSlice(alloc);
        errdefer alloc.free(arg);
        try args.append(alloc, arg);
    }

    return try args.toOwnedSlice(alloc);
}

/// Free the arguments a `parseCommandArgs` call returned.
pub fn freeCommandArgs(alloc: std.mem.Allocator, args: [][]u8) void {
    for (args) |a| alloc.free(a);
    alloc.free(args);
}

/// The text a template command sends to the model.
///
/// The arguments of the command are the ones the template body refers to.
pub fn expand(alloc: std.mem.Allocator, t: Template, args_text: []const u8) ![]u8 {
    const args = try parseCommandArgs(alloc, args_text);
    defer freeCommandArgs(alloc, args);
    return render(alloc, t.body, args);
}

/// Render a template body with the arguments substituted.
///
/// `$1`, `$10`, ... are the positional arguments, `$@` and `$ARGUMENTS` are all
/// of them joined by a space. `${1:-fallback}` and `${@:-fallback}` take a
/// fallback, and `${@:2}` / `${@:2:3}` take a slice. Other syntax is literal.
pub fn render(alloc: std.mem.Allocator, body: []const u8, args: []const []const u8) ![]u8 {
    return renderLimited(alloc, body, args, std.math.maxInt(usize));
}

/// A substitution can repeat all arguments. Bound the output during
/// expansion so repeated placeholders cannot multiply a small RPC line
/// into an unbounded allocation. Each individual argument list is bounded
/// by the transport and each literal by the template file limit.
pub fn renderLimited(alloc: std.mem.Allocator, body: []const u8, args: []const []const u8, limit: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < body.len) {
        if (out.items.len > limit) return error.ExpansionTooLarge;
        const ch = body[i];
        if (ch != '$') {
            try out.append(alloc, ch);
            i += 1;
            continue;
        }
        if (i + 1 >= body.len) {
            try out.append(alloc, ch);
            i += 1;
            continue;
        }
        const next = body[i + 1];
        if (next == '{') {
            if (std.mem.indexOfScalarPos(u8, body, i + 2, '}')) |close| {
                if (try renderBraced(alloc, &out, body[i + 2 .. close], args)) {
                    i = close + 1;
                    continue;
                }
            }
        }
        if (std.ascii.isDigit(next)) {
            const end = indexOfNonDigit(body, i + 1);
            const number = digitValue(body[i + 1 .. end]);
            if (number > 0 and number <= args.len) try out.appendSlice(alloc, args[number - 1]);
            i = end;
            continue;
        }
        if (next == '@') {
            try joinArgs(alloc, &out, args);
            i += 2;
            continue;
        }
        if (std.mem.startsWith(u8, body[i..], "$ARGUMENTS")) {
            try joinArgs(alloc, &out, args);
            i += "$ARGUMENTS".len;
            continue;
        }
        // A `$` that starts nothing is text.
        try out.append(alloc, ch);
        i += 1;
    }

    if (out.items.len > limit) return error.ExpansionTooLarge;
    return try out.toOwnedSlice(alloc);
}

test "PZZ RPC prompt expansion enforces the limit on the last substitution and midway" {
    const a = std.testing.allocator;
    const args = &[_][]const u8{ "abc", "def" };
    const exact = try renderLimited(a, "$1 $2", args, 7);
    defer a.free(exact);
    try std.testing.expectEqualStrings("abc def", exact);
    for ([_][]const u8{ "$@$@", "$1$1$2", "$1$ARGUMENTS", "$1${@:1:2}", "$1${3:-abcdef}", "$@$@tail" }) |template| {
        try std.testing.expectError(error.ExpansionTooLarge, renderLimited(a, template, args, 7));
    }
}

/// The arguments joined by a space.
///
/// The result is written into `out`, which the caller owns: a local buffer
/// would be gone by the time the caller reads it.
fn joinArgs(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    args: []const []const u8,
) !void {
    for (args, 0..) |a, i| {
        if (i > 0) try out.append(alloc, ' ');
        try out.appendSlice(alloc, a);
    }
}

/// Match exactly the two braced alternatives in Pi's substitution regex.
/// A non-match consumes no input, allowing a later dollar inside it to match.
fn renderBraced(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    inner: []const u8,
    args: []const []const u8,
) !bool {
    const target_end = if (std.mem.startsWith(u8, inner, "ARGUMENTS"))
        "ARGUMENTS".len
    else if (std.mem.startsWith(u8, inner, "@"))
        @as(usize, 1)
    else
        indexOfNonDigit(inner, 0);
    if (target_end > 0 and std.mem.startsWith(u8, inner[target_end..], ":-")) {
        const fallback = inner[target_end + 2 ..];
        if (inner[0] == '@' or inner[0] == 'A') {
            // JS truthiness applies to args.join(" "), not args.length.
            const has_value = args.len > 1 or (args.len == 1 and args[0].len > 0);
            if (has_value) try joinArgs(alloc, out, args) else try out.appendSlice(alloc, fallback);
        } else {
            const number = digitValue(inner[0..target_end]);
            if (number > 0 and number <= args.len and args[number - 1].len > 0)
                try out.appendSlice(alloc, args[number - 1])
            else
                try out.appendSlice(alloc, fallback);
        }
        return true;
    }
    if (!std.mem.startsWith(u8, inner, "@:")) return false;
    const start_end = indexOfNonDigit(inner, 2);
    if (start_end == 2) return false;
    var limit: usize = std.math.maxInt(usize);
    if (start_end != inner.len) {
        if (inner[start_end] != ':') return false;
        const count_end = indexOfNonDigit(inner, start_end + 1);
        if (count_end != inner.len or count_end == start_end + 1) return false;
        limit = digitValue(inner[start_end + 1 ..]);
    }
    const number = digitValue(inner[2..start_end]);
    const start = @min(if (number > 0) number - 1 else 0, args.len);
    const count = @min(limit, args.len - start);
    try joinArgs(alloc, out, args[start .. start + count]);
    return true;
}

/// Decimal overflow is an out-of-range index/length, like JS parseInt's huge
/// Number values. Saturation avoids wrapping an oversized positional argument.
fn digitValue(digits: []const u8) usize {
    var value: usize = 0;
    for (digits) |ch| value = value *| 10 +| (ch - '0');
    return value;
}
fn indexOfNonDigit(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {}
    return i;
}

/// The last path component of a path, without its extension.
fn basenameOf(path: []const u8) []const u8 {
    var base = path;
    if (std.mem.lastIndexOfScalar(u8, base, '/')) |sep| base = base[sep + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '\\')) |sep| base = base[sep + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
        if (dot > 0) base = base[0..dot];
    }
    return base;
}

test "render substitutes the positional arguments" {
    const alloc = std.testing.allocator;
    const out = try render(alloc, "review $1 and $2", &.{ "a", "b" });
    defer alloc.free(out);
    try std.testing.expectEqualStrings("review a and b", out);
}

test "render substitutes all the arguments" {
    const alloc = std.testing.allocator;
    const out = try render(alloc, "say: $@", &.{ "a", "b", "c" });
    defer alloc.free(out);
    try std.testing.expectEqualStrings("say: a b c", out);
}

test "render takes a fallback for a missing argument" {
    const alloc = std.testing.allocator;
    const out = try render(alloc, "${1:-none} ${2:-none}", &.{"a"});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a none", out);
}

test "render takes a slice of the arguments" {
    const alloc = std.testing.allocator;
    // A slice is counted from 1, the way the arguments themselves are.
    const out = try render(alloc, "${@:1:2}", &.{ "a", "b", "c" });
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a b", out);

    const rest = try render(alloc, "${@:2}", &.{ "a", "b", "c" });
    defer alloc.free(rest);
    try std.testing.expectEqualStrings("b c", rest);

    const two = try render(alloc, "${@:2:2}", &.{ "a", "b", "c" });
    defer alloc.free(two);
    try std.testing.expectEqualStrings("b c", two);
}

test "render takes a fallback for all the arguments" {
    const alloc = std.testing.allocator;
    const out = try render(alloc, "${ARGUMENTS:-none} ${@:-none}", &.{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("none none", out);
}

test "render takes the fallback for an empty argument" {
    const alloc = std.testing.allocator;
    const out = try render(alloc, "${1:-none}", &.{""});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("none", out);
}

test "parseCommandArgs splits a command the way a shell would" {
    const alloc = std.testing.allocator;
    const args = try parseCommandArgs(alloc, "one \"two three\" 'four five' six");
    defer freeCommandArgs(alloc, args);
    try std.testing.expectEqual(@as(usize, 4), args.len);
    try std.testing.expectEqualStrings("one", args[0]);
    try std.testing.expectEqualStrings("two three", args[1]);
    try std.testing.expectEqualStrings("four five", args[2]);
    try std.testing.expectEqualStrings("six", args[3]);
}

test "a named plain Markdown file is a prompt template" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "plain.md",
        .data = "just text, no frontmatter\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}plain.md", .{ base, std.fs.path.sep });
    defer alloc.free(path);

    var loaded = try loadPaths(alloc, &.{path}, .warn);
    defer loaded.deinit(alloc);
    const templates = loaded.templates;
    try std.testing.expectEqual(@as(usize, 1), templates.len);
    try std.testing.expectEqualStrings("just text, no frontmatter\n", templates[0].body);
}

test "an unclosed frontmatter fence remains plain Markdown" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "broken.md",
        .data = "---\ndescription: no closing fence\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}broken.md", .{ base, std.fs.path.sep });
    defer alloc.free(path);

    var loaded = try loadPaths(alloc, &.{path}, .warn);
    defer loaded.deinit(alloc);
    const templates = loaded.templates;
    try std.testing.expectEqualStrings("---\ndescription: no closing fence\n", templates[0].body);
}

test "the user prompt directory holds a template that a command can name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tmp.dir.realPathFileAlloc(iog.get(), ".", alloc);
    defer alloc.free(home);

    try iog.makePath(tmp.dir, ".pz/prompts");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/prompts/review.md",
        .data = "---\ndescription: Review a change\n---\nReview $1\n",
    });

    var loaded = try discover(alloc, home, false, &.{}, .warn);
    defer loaded.deinit(alloc);
    const templates = loaded.templates;

    try std.testing.expectEqual(@as(usize, 1), templates.len);
    try std.testing.expectEqualStrings("review", templates[0].name);
    const found = findByName(templates, "review");
    try std.testing.expect(found != null);
    const expanded = try expand(alloc, found.?.*, "the change");
    defer alloc.free(expanded);
    // pi's `$1` is the FIRST positional argument; `$@` (or `$ARGUMENTS`) is all
    // of them joined by a space.
    try std.testing.expectEqualStrings("Review the", expanded);

    const all = try render(alloc, "Review $@", &.{ "the", "change" });
    defer alloc.free(all);
    try std.testing.expectEqualStrings("Review the change", all);
}

test "a template with no description takes the first line of its body" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "nod.md",
        .data = "---\nargument-hint: <file>\n---\nThe first line of the body\nand the rest\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}nod.md", .{ base, std.fs.path.sep });
    defer alloc.free(path);

    var loaded = try loadPaths(alloc, &.{path}, .warn);
    defer loaded.deinit(alloc);
    const templates = loaded.templates;
    try std.testing.expectEqual(@as(usize, 1), templates.len);
    try std.testing.expectEqualStrings("The first line of the body", templates[0].description);
}

test "render follows installed Pi dollar matching without an escape special case" {
    const alloc = std.testing.allocator;
    const out = try render(alloc, "costs $$5", &.{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("costs $", out);
}

test "parseTemplate reads the frontmatter and the body" {
    const alloc = std.testing.allocator;
    const raw =
        \\---
        \\description: Review a change
        \\argument-hint: <file>
        \\---
        \\Review $1
    ;
    const parsed = (try parseTemplate(alloc, raw)) orelse return error.TestUnexpectedResult;
    defer {
        if (parsed.description.len > 0) alloc.free(parsed.description);
        if (parsed.argument_hint.len > 0) alloc.free(parsed.argument_hint);
        if (parsed.body.len > 0) alloc.free(parsed.body);
    }
    try std.testing.expectEqualStrings("Review a change", parsed.description);
    try std.testing.expectEqualStrings("<file>", parsed.argument_hint);
    try std.testing.expectEqualStrings("Review $1", parsed.body);
}

test "loadPaths reads a template file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "review.md",
        .data = "---\ndescription: Review a change\n---\nReview $1\n",
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}review.md", .{ base, std.fs.path.sep });
    defer alloc.free(path);

    var loaded = try loadPaths(alloc, &.{path}, .warn);
    defer loaded.deinit(alloc);
    const templates = loaded.templates;

    try std.testing.expectEqual(@as(usize, 1), templates.len);
    try std.testing.expectEqualStrings("review", templates[0].name);
    try std.testing.expectEqualStrings("Review a change", templates[0].description);
    try std.testing.expectEqualStrings("Review $1", templates[0].body);
}

const PiPromptSnap = struct {
    body: []const u8,
    description: []const u8,
    argument_hint: []const u8,
};

test "Pi plaintext normalization preserves body whitespace and description line" {
    const alloc = std.testing.allocator;
    const parsed = (try parseTemplate(alloc, "\xef\xbb\xbf\r\n  Review $1  \rNext\r\n")) orelse return error.TestUnexpectedResult;
    defer {
        alloc.free(parsed.body);
        alloc.free(parsed.description);
        alloc.free(parsed.argument_hint);
    }
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\app.prompt_template.PiPromptSnap
        \\  .body: []const u8
        \\    "
        \\  Review $1  
        \\Next
        \\"
        \\  .description: []const u8
        \\    "  Review $1  "
        \\  .argument_hint: []const u8
        \\    ""
    ).expectEqual(PiPromptSnap{ .body = parsed.body, .description = parsed.description, .argument_hint = parsed.argument_hint });
}

test "Pi frontmatter trims body and decodes scalar metadata" {
    const alloc = std.testing.allocator;
    const parsed = (try parseTemplate(alloc, "---\rdescription: \"Review\\nchange\" # comment\rargument-hint: 'it''s a file'\r---\r\n \tBody $1 \t\r\n")) orelse return error.TestUnexpectedResult;
    defer {
        alloc.free(parsed.body);
        alloc.free(parsed.description);
        alloc.free(parsed.argument_hint);
    }
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\app.prompt_template.PiPromptSnap
        \\  .body: []const u8
        \\    "Body $1"
        \\  .description: []const u8
        \\    "Review
        \\change"
        \\  .argument_hint: []const u8
        \\    "it's a file"
    ).expectEqual(PiPromptSnap{ .body = parsed.body, .description = parsed.description, .argument_hint = parsed.argument_hint });
}

test "Pi regex replacement is single pass with complete digit runs and literal unsupported forms" {
    const alloc = std.testing.allocator;
    const args = [_][]const u8{ "$2", "", "three", "four", "five", "six", "seven", "eight", "nine", "ten" };
    const out = try render(alloc, "$0|$01|$10|$100|$$1|${1}|${@}|${ARGUMENTS}|${2:-$1}|${@:-none}|${@:0:2}|${@:02:0}|${@:10}|${@:x}|${1:-a}tail", &args);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("|$2|ten||$$2|${1}|${@}|${ARGUMENTS}|$1|$2  three four five six seven eight nine ten|$2 ||ten|${@:x}|$2tail", out);
}

test "Pi all argument defaults use the joined value truthiness" {
    const alloc = std.testing.allocator;
    const out = try render(alloc, "${@:-fallback}|${ARGUMENTS:-fallback}|${0:-zero}|${999999999999999999999999999999:-huge}", &.{""});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("fallback|fallback|zero|huge", out);
}

test "Pi argument splitting recognizes ECMAScript whitespace and keeps quote semantics" {
    const alloc = std.testing.allocator;
    const args = try parseCommandArgs(alloc, "one\xc2\xa0two\xe2\x80\xa8'three four'\xef\xbb\xbffive\xc2\x85six \"\" 'unterminated");
    defer freeCommandArgs(alloc, args);
    // U+0085 is not ECMAScript whitespace, and the quoted empty string is an
    // argument of its own (`hasToken`, new in 1.4.0).
    try std.testing.expectEqual(@as(usize, 6), args.len);
    const out = try render(alloc, "$1|$2|$3|$4|$5|$6", args);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("one|two|three four|five\xc2\x85six||unterminated", out);
}

test "Pi frontmatter unsupported YAML produces a strict diagnostic" {
    try std.testing.expectError(error.UnsupportedTemplateFrontmatter, parseTemplate(std.testing.allocator, "---\ndescription: |\n  A long description\n---\nBody"));
    try std.testing.expectError(error.InvalidTemplateFile, parseTemplate(std.testing.allocator, "---\ndescription: first\ndescription: second\n---\nBody"));
}

test "Pi frontmatter refuses unquoted YAML dot leading numbers" {
    const alloc = std.testing.allocator;
    const numeric = [_][]const u8{ ".0", ".5", ".5e2", ".5E+2", ".5e-2", "+.0", "-.0", "+.5", "-.5e2", ".inf", ".Inf", ".INF", "+.inf", "-.Inf", ".nan", ".NaN", ".NAN" };
    for (numeric) |scalar| {
        const raw = try std.fmt.allocPrint(alloc, "---\ndescription: {s}\n---\nBody", .{scalar});
        defer alloc.free(raw);
        // Free an unexpected success too, so RED reports the semantic mismatch.
        const result = parseTemplate(alloc, raw);
        if (result) |parsed| {
            if (parsed) |value| {
                alloc.free(value.body);
                alloc.free(value.description);
                alloc.free(value.argument_hint);
            }
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.UnsupportedTemplateFrontmatter, err);
    }
}

test "Pi frontmatter keeps dot leading string scalars and quoted numbers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { scalar: []const u8, expected: []const u8 }{
        .{ .scalar = ".envfile", .expected = ".envfile" },
        .{ .scalar = ".5env", .expected = ".5env" },
        .{ .scalar = ".5e", .expected = ".5e" },
        .{ .scalar = ".5e+", .expected = ".5e+" },
        .{ .scalar = ".iNF", .expected = ".iNF" },
        .{ .scalar = ".Nan", .expected = ".Nan" },
        .{ .scalar = "'.0'", .expected = ".0" },
        .{ .scalar = "\".5e2\"", .expected = ".5e2" },
    };
    for (cases) |case| {
        const raw = try std.fmt.allocPrint(alloc, "---\ndescription: {s}\n---\nBody", .{case.scalar});
        defer alloc.free(raw);
        const parsed = (try parseTemplate(alloc, raw)) orelse return error.TestUnexpectedResult;
        defer {
            alloc.free(parsed.body);
            alloc.free(parsed.description);
            alloc.free(parsed.argument_hint);
        }
        try std.testing.expectEqualStrings(case.expected, parsed.description);
    }
}

test "Pi description truncation counts UTF16 units instead of UTF8 bytes" {
    const alloc = std.testing.allocator;
    const line = "ééééééééééééééééééééééééééééééé";
    const parsed = (try parseTemplate(alloc, line)) orelse return error.TestUnexpectedResult;
    defer {
        alloc.free(parsed.body);
        alloc.free(parsed.description);
        alloc.free(parsed.argument_hint);
    }
    try std.testing.expectEqualStrings(line, parsed.description);
}

test "Pi UTF16 description clipping preserves whole pairs and replaces a lone high surrogate" {
    const alloc = std.testing.allocator;
    const prefix58: [58]u8 = @splat('a');
    const prefix59: [59]u8 = @splat('a');
    const paired_line = prefix58 ++ "😀x".*;
    const paired_expected = prefix58 ++ "😀...".*;
    const paired = try descriptionOf(alloc, &paired_line);
    defer alloc.free(paired);
    try std.testing.expectEqualStrings(&paired_expected, paired);
    const split_line = prefix59 ++ "😀".*;
    const split_expected = prefix59 ++ "�...".*;
    const split = try descriptionOf(alloc, &split_line);
    defer alloc.free(split);
    try std.testing.expectEqualStrings(&split_expected, split);
    try std.testing.expectError(error.InvalidTemplateEncoding, parseTemplate(alloc, "bad\xff"));
}

test "Pi frontmatter empty block closing prefix and fallback truthiness" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, body: []const u8, description: []const u8 }{
        .{ .raw = "---\n---\n \tBody \n", .body = "Body", .description = "Body" },
        .{ .raw = "---x\n---suffix\nBody\n", .body = "suffix\nBody", .description = "suffix" },
        .{ .raw = "---\ndescription: false\nargument_hint: ignored\n---\n  Body  \nNext", .body = "Body  \nNext", .description = "Body  " },
        .{ .raw = "\n  \n", .body = "\n  \n", .description = "" },
    };
    for (cases) |case| {
        const parsed = (try parseTemplate(alloc, case.raw)) orelse return error.TestUnexpectedResult;
        defer {
            alloc.free(parsed.body);
            alloc.free(parsed.description);
            alloc.free(parsed.argument_hint);
        }
        try std.testing.expectEqualStrings(case.body, parsed.body);
        try std.testing.expectEqualStrings(case.description, parsed.description);
        try std.testing.expectEqualStrings("", parsed.argument_hint);
    }
}

test "Pi prompt parsing expansion and rejected YAML clean up allocation failures" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const parsed = (try parseTemplate(alloc, "---\ndescription: \"Review\\nchange\"\nargument-hint: '<file>'\n---\nReview $1 and ${2:-none}")) orelse return error.TestUnexpectedResult;
            defer {
                alloc.free(parsed.body);
                alloc.free(parsed.description);
                alloc.free(parsed.argument_hint);
            }
            const args = try parseCommandArgs(alloc, "first 'second argument' third fourth fifth sixth seventh eighth ninth");
            defer freeCommandArgs(alloc, args);
            const out = try render(alloc, parsed.body, args);
            defer alloc.free(out);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
    const Rejected = struct {
        fn run(alloc: std.mem.Allocator) !void {
            _ = parseTemplate(alloc, "---\ndescription: already allocated\nargument-hint: |\n  unsupported\n---\nBody") catch |err| switch (err) {
                error.UnsupportedTemplateFrontmatter => return,
                else => return err,
            };
            return error.TestUnexpectedResult;
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Rejected.run, .{});
}

test "RO01 template command names release earlier names on allocation failure" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const templates = [_]Template{
                .{ .name = "zeta", .description = "", .argument_hint = "", .body = "" },
                .{ .name = "alpha", .description = "", .argument_hint = "", .body = "" },
                .{ .name = "zeta", .description = "", .argument_hint = "", .body = "" },
            };
            const names = try commandNamesAlloc(alloc, &templates);
            defer {
                for (names) |name| alloc.free(name);
                alloc.free(names);
            }
            const summary = try std.mem.join(alloc, "|", names);
            defer alloc.free(summary);
            try (@import("ohsnap"){}).snap(@src(),
                \\[]u8
                \\  "/zeta|/alpha|/zeta"
            ).expectEqual(summary);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "prompt_template directory listing follows Pi's readdir order" {
    // Pi's `loadTemplatesFromDir` (`core/prompt-templates.js:142`) lists the
    // directory with `readdirSync` and pushes the templates in that order, with
    // no later sort, and the run's command list and its duplicate-name winner
    // (`dedupePrompts`) follow it. `readdirSync` goes through libuv's
    // `uv_fs_scandir`, which sorts names with `strcmp` on POSIX; Windows lists
    // in NTFS order on both sides, so only the POSIX listing is byte order.
    // The files are created in reverse name order so a raw `Dir.iterate()`
    // listing (an ext4 hash order here) cannot pass by accident.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const created = [_][]const u8{ "l", "k", "j", "i", "h", "g", "f", "e", "d", "c", "b", "a" };
    var name_buf: [16]u8 = undefined;
    for (created) |name| {
        try tmp.dir.writeFile(iog.get(), .{
            .sub_path = try std.fmt.bufPrint(&name_buf, "{s}.md", .{name}),
            .data = "Body\n",
        });
    }
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);

    var loaded = try loadPaths(alloc, &.{base}, .warn);
    defer loaded.deinit(alloc);

    try std.testing.expectEqual(@as(usize, created.len), loaded.templates.len);
    const expected = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l" };
    for (loaded.templates, expected) |template, name| {
        try std.testing.expectEqualStrings(name, template.name);
    }
}

test "PI140-P09-template-diagnostics" {
    // Pi 1.4.0 (`core/prompt-templates.js`) returns `{ templates, diagnostics }`
    // and reports a template file it cannot read or parse as a
    // `{ type: "warning", message, path }` diagnostic instead of failing the
    // load; one broken template never takes the run down.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "prompts");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "prompts/good.md",
        .data = "---\ndescription: Good\n---\nGood $1\n",
    });
    // A block scalar is YAML this loader does not support: a parse failure.
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "prompts/broken.md",
        .data = "---\ndescription: |\n  A block scalar\n---\nBody\n",
    });
    // Over the loader's read bound: a read failure, not a parse one.
    const huge = try alloc.alloc(u8, max_file_bytes + 1);
    defer alloc.free(huge);
    @memset(huge, 'a');
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "prompts/huge.md", .data = huge });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const dir = try std.fmt.allocPrint(alloc, "{s}{c}prompts", .{ base, std.fs.path.sep });
    defer alloc.free(dir);

    var loaded = try loadPaths(alloc, &.{dir}, .warn);
    defer loaded.deinit(alloc);

    // The load carries on: the template that did read is still a command.
    try std.testing.expectEqual(@as(usize, 1), loaded.templates.len);
    try std.testing.expectEqualStrings("good", loaded.templates[0].name);

    // Each failure is a warning that names the file it is about.
    try std.testing.expectEqual(@as(usize, 2), loaded.diagnostics.len);
    var parsed_paths: usize = 0;
    var read_paths: usize = 0;
    for (loaded.diagnostics) |d| {
        try std.testing.expectEqual(Level.warning, d.level);
        try std.testing.expect(d.message.len > 0);
        if (std.mem.endsWith(u8, d.path, "broken.md")) {
            try std.testing.expect(std.mem.startsWith(u8, d.message, "failed to parse prompt template file: "));
            parsed_paths += 1;
        } else if (std.mem.endsWith(u8, d.path, "huge.md")) {
            try std.testing.expect(std.mem.startsWith(u8, d.message, "failed to read prompt template file: "));
            read_paths += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), parsed_paths);
    try std.testing.expectEqual(@as(usize, 1), read_paths);

    // A file the user names is reported the same way rather than raising.
    const broken_path = try std.fmt.allocPrint(alloc, "{s}{c}broken.md", .{ dir, std.fs.path.sep });
    defer alloc.free(broken_path);
    var named = try loadPaths(alloc, &.{broken_path}, .warn);
    defer named.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), named.templates.len);
    try std.testing.expectEqual(@as(usize, 1), named.diagnostics.len);

    // The run's own prompt directory reports the same way, and the templates
    // around the broken one are still the run's commands.
    try iog.makePath(tmp.dir, "home/.pz/prompts");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/prompts/broken.md",
        .data = "---\ndescription: |\n  A block scalar\n---\nBody\n",
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/prompts/fine.md", .data = "Fine\n" });
    const home = try std.fmt.allocPrint(alloc, "{s}{c}home", .{ base, std.fs.path.sep });
    defer alloc.free(home);
    var discovered = try discover(alloc, home, false, &.{}, .warn);
    defer discovered.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), discovered.templates.len);
    try std.testing.expectEqualStrings("fine", discovered.templates[0].name);
    try std.testing.expectEqual(@as(usize, 1), discovered.diagnostics.len);

    // Native mode keeps its own contract: the same file fails the load.
    try std.testing.expectError(error.UnsupportedTemplateFrontmatter, loadPaths(alloc, &.{broken_path}, .fail));

    // Pi keeps a quoted empty string as an argument (`hasToken`), so a template
    // can tell `/cmd ""` from `/cmd`.
    const args = try parseCommandArgs(alloc, "\"\"");
    defer freeCommandArgs(alloc, args);
    try std.testing.expectEqual(@as(usize, 1), args.len);
    try std.testing.expectEqual(@as(usize, 0), args[0].len);

    const quoted = try expand(alloc, .{ .name = "cmd", .description = "", .argument_hint = "", .body = "[$1][$@]" }, "\"\"");
    defer alloc.free(quoted);
    try std.testing.expectEqualStrings("[][]", quoted);
}
