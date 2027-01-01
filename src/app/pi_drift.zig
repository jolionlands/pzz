//! Drift detector D1: the Pi-side files pz mirrors, by digest.
//!
//! pz cannot run a TypeScript extension, so it carries native ports of a few of them. A port is
//! written against one state of the source. This module holds what is needed to say that the
//! source on disk is no longer that state: the record of the owner's Hub extension, the two
//! digest rules, the shape of a re-exporting stub, and the line a run prints.
//!
//! It is visibility only. Nothing here decides what a run publishes, and no tool is turned off
//! for a file that changed: the native tools are pz's own, and a recorded digest says which bytes
//! pz was last reviewed against (`plugin_enable.matchFile`).
const std = @import("std");

const Allocator = std.mem.Allocator;

/// A mirrored file whose digest on disk is not the recorded one.
pub const Drift = struct {
    /// The file that was hashed. For a re-exporting stub it is the file the stub names.
    path: []const u8,
    /// What pz mirrors from it.
    mirrors: []const u8,
    /// `bytes`: the digest of the file as it is. `text`: of its text with every CRLF read as LF.
    digest_of: []const u8,
    /// The recorded digest, lowercase hex sha256.
    expected: []const u8,
    /// The digest on disk; null when the file gave none, and `unread` says why.
    actual: ?[]const u8,
    /// Why there is no digest; null when there is one.
    unread: ?Unread = null,
    /// The native tools that go with the file. They stay published. Empty for a file that brings
    /// no tool by itself (a source of the Hub extension).
    tools: []const []const u8,

    /// Every slice but the tool names is owned.
    pub fn deinit(self: *Drift, alloc: Allocator) void {
        alloc.free(self.path);
        alloc.free(self.expected);
        if (self.actual) |digest| alloc.free(digest);
        alloc.free(self.tools);
    }
};

/// Why a mirrored file gave no digest. They ask for different things: a file that is gone was
/// moved or uninstalled, one that may not be opened is a matter of rights.
pub const Unread = enum {
    /// There is no such file.
    not_found,
    /// The process may not open or read it.
    access_denied,
    /// It is larger than the limit a mirrored file is read under.
    too_large,
    /// Anything else: a path that names no file, a directory, an I/O error.
    other,
};

/// The reason an error of opening or reading a file stands for.
pub fn unreadOf(err: anyerror) Unread {
    return switch (err) {
        error.FileNotFound, error.NotDir => .not_found,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.StreamTooLong, error.FileTooBig => .too_large,
        else => .other,
    };
}

pub const pinned_extension = "pinned Pi extension";
pub const hub_extension = "Hub extension for Pi";

pub const Pin = struct { name: []const u8, sha256_hex: []const u8 };

/// The owner's Hub extension for Pi (`hub-port/integrations/pi`): the entry and the six
/// sources it imports, as text digests, recorded on 2026-12-02 from the files Pi loads on the
/// owner's laptop. `catalog.ts` and `model-limits.ts` are the 2026-11-28 state that pz's lane ids
/// were ported from. A file that differs changed after that record, and pz's port of it has not
/// been compared with the new text.
///
/// The record is the state of the files, not a statement that the port equals them. What was
/// compared with these bytes on 2026-12-02:
///
/// - `workflow-tools.ts`: its twelve descriptions are the port's (`core/tools/hub_tool.zig`),
///   without the word Pi. The port defers more of the tools than the file does.
/// - `provider-hub.ts`: six of its eight descriptions are the port's. Those of
///   `subagent_spawn` and `subagent_batch` begin with "Hub lane, not a pi-subagents child: "
///   in the file; the port says when to use `subagent` instead. Its TypeBox schemas were not compared.
///
/// The argument oracle (`core/tools/hub_pi_reference.json`) ran earlier bytes of both files.
pub const hub_sources = [_]Pin{
    .{ .name = "provider-hub.ts", .sha256_hex = "b8fec4e5bc7c421481af66205dc9cbeb2e776ee4650c8eba0eae0afe5e09c2fb" },
    .{ .name = "catalog.ts", .sha256_hex = "17c744628244d286cfe38f1721e7e9ae1ecea901a4e527289b1b06e55385c3a8" },
    .{ .name = "model-limits.ts", .sha256_hex = "af9ff4f69c517c5cc6ca8b894c5e7fc05722d3d29f97a6738dce3d4f101f09b2" },
    .{ .name = "client.ts", .sha256_hex = "2e8bcbded82ce48ad0d4cf2ec33acb74688802a8e88b7e9a9b79309f2df219f4" },
    .{ .name = "credentials.ts", .sha256_hex = "bb0acf4c799870c9e6c78477508a8fc705d941d8f943ef31c281282840b3ef1c" },
    .{ .name = "workflow-tools.ts", .sha256_hex = "c829367c8448d7bd84ddb8d1454031ba14fdfa2f9659ad6f4c62eefa40c32cc6" },
    .{ .name = "activity.ts", .sha256_hex = "4b3aeaf4ef918566979480d969716eb785087d880315a5abd719a91073834264" },
};

/// Where `workflow-tools.ts` reads the workflow schema, from the root of the checkout that holds
/// `integrations/pi` (`resolve(dirname(import.meta.url), "../../src/hub/src/protocol/…")`).
pub const hub_schema_path = "src/hub/src/protocol/workflow_schemas.json";

/// pz's copy of that schema: the file the `hub_*` tool schemas are cut from
/// (`core/tools/hub_tool.zig`). The file on disk is compared with this copy, as text.
pub const hub_schema = @embedFile("../core/tools/hub_workflow_schemas.json");

/// The largest stub that is read to find what it re-exports, and the largest mirrored source.
pub const max_stub_bytes: usize = 64 * 1024;
pub const max_source_bytes: usize = 4 * 1024 * 1024;

/// Lowercase hex sha256 of a text with every CRLF read as LF. The Hub sources are files of a
/// git checkout, where the line endings follow the machine's setting; that is not a change.
pub fn textDigest(text: []const u8) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var rest = text;
    while (std.mem.indexOf(u8, rest, "\r\n")) |at| {
        hasher.update(rest[0..at]);
        rest = rest[at + 1 ..];
    }
    hasher.update(rest);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// What a re-exporting stub names: the text is `export { default } from "<file>";` and nothing
/// else but `//` comments and blank lines. Pi's setup script writes the owner's
/// `provider-hub.ts` that way, so the bytes that matter are the named file's. Null for any
/// other text, and for a name with a backslash (an escape in a JavaScript string).
pub fn reexportSpec(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        if (found != null) return null;
        var rest = line;
        for ([_][]const u8{ "export", "{", "default", "}", "from" }) |word| {
            rest = std.mem.trimStart(u8, rest, " \t");
            if (!std.mem.startsWith(u8, rest, word)) return null;
            rest = rest[word.len..];
        }
        rest = std.mem.trim(u8, rest, " \t");
        if (std.mem.endsWith(u8, rest, ";")) rest = std.mem.trimEnd(u8, rest[0 .. rest.len - 1], " \t");
        if (rest.len < 3) return null;
        const quote = rest[0];
        if (quote != '"' and quote != '\'') return null;
        if (rest[rest.len - 1] != quote) return null;
        const spec = rest[1 .. rest.len - 1];
        if (std.mem.indexOfScalar(u8, spec, quote) != null) return null;
        if (std.mem.indexOfScalar(u8, spec, '\\') != null) return null;
        found = spec;
    }
    return found;
}

/// Order of the report: by path.
pub fn before(_: void, a: Drift, b: Drift) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn baseName(path: []const u8) []const u8 {
    const cut = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |at| at + 1 else 0;
    return path[cut..];
}

/// The one line a run prints when mirrored files differ; nothing when none does. It names files
/// by their last component, which is a name pz matched or recorded, never text from a file.
pub fn writeLine(out: *std.Io.Writer, drift: []const Drift) std.Io.Writer.Error!void {
    if (drift.len == 0) return;
    const verb: []const u8 = if (drift.len == 1) "file differs" else "files differ";
    try out.print("Warning: {d} Pi {s} from what pz was reviewed against: ", .{ drift.len, verb });
    for (drift, 0..) |item, index| {
        if (index != 0) try out.writeAll(", ");
        try out.writeAll(baseName(item.path));
    }
    try out.writeAll(". No tool is turned off for that. Details: \"drift\" in pz --inspect-pi-profile\n");
}

test "D1 text digest: CRLF is read as LF, a lone CR is kept" {
    const lf = textDigest("a\nb\n");
    const summary = try std.fmt.allocPrint(std.testing.allocator, "crlf={}; mixed={}; lone_cr={}; empty={s}", .{
        std.mem.eql(u8, &lf, &textDigest("a\r\nb\r\n")),
        std.mem.eql(u8, &lf, &textDigest("a\r\nb\n")),
        std.mem.eql(u8, &lf, &textDigest("a\rb\n")),
        textDigest("")[0..16],
    });
    defer std.testing.allocator.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "crlf=true; mixed=true; lone_cr=false; empty=e3b0c44298fc1c14"
    ).expectEqual(summary);
}

test "D1 unread: what an error of opening or reading a file stands for" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    for ([_]anyerror{
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.StreamTooLong,
        error.FileTooBig,
        error.IsDir,
        error.InputOutput,
        error.OutOfMemory,
    }) |err| {
        const row = try std.fmt.allocPrint(std.testing.allocator, "{s}: {s}\n", .{ @errorName(err), @tagName(unreadOf(err)) });
        defer std.testing.allocator.free(row);
        try out.appendSlice(std.testing.allocator, row);
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "FileNotFound: not_found
        \\NotDir: not_found
        \\AccessDenied: access_denied
        \\PermissionDenied: access_denied
        \\StreamTooLong: too_large
        \\FileTooBig: too_large
        \\IsDir: other
        \\InputOutput: other
        \\OutOfMemory: other
        \\"
    ).expectEqual(out.items);
}

test "D1 re-export stub: only a file that does nothing but re-export its default names a target" {
    const Row = struct { text: []const u8 };
    const rows = [_]Row{
        // What Pi's setup script writes.
        .{ .text = "// Hub integration; managed by scripts/setup_pi.py.\nexport { default } from \"C:/port/integrations/pi/provider-hub.ts\";\n" },
        .{ .text = "export { default } from './provider-hub.ts'\r\n" },
        .{ .text = "\n\n  export{default}from\"../x.ts\" ;\n// trailing note\n" },
        // Not stubs: a second statement, another export shape, the real extension, odd quoting.
        .{ .text = "export { default } from \"./a.ts\";\nexport const x = 1;\n" },
        .{ .text = "export { default as default } from \"./a.ts\";\n" },
        .{ .text = "export * from \"./a.ts\";\n" },
        .{ .text = "import { VERSION } from \"pi\";\nexport default function (pi) {}\n" },
        .{ .text = "export { default } from \"C:\\\\port\\\\a.ts\";\n" },
        .{ .text = "export { default } from \"./a.ts';\n" },
        .{ .text = "export { default } from \"\";\n" },
        .{ .text = "export { default } from \"./a\"b.ts\";\n" },
        .{ .text = "// only a comment\n" },
        .{ .text = "" },
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    for (rows) |row| {
        try out.appendSlice(std.testing.allocator, reexportSpec(row.text) orelse "-");
        try out.append(std.testing.allocator, '\n');
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "C:/port/integrations/pi/provider-hub.ts
        \\./provider-hub.ts
        \\../x.ts
        \\-
        \\-
        \\-
        \\-
        \\-
        \\-
        \\-
        \\-
        \\-
        \\-
        \\"
    ).expectEqual(out.items);
}

test "D1 startup line: nothing without drift, one line that names the files and says no tool is turned off" {
    const tools = [_][]const u8{ "todo_write", "todo_read" };
    const web = [_][]const u8{"web_fetch"};
    const drift = [_]Drift{
        .{ .path = "C:/port/integrations/pi/catalog.ts", .mirrors = hub_extension, .digest_of = "text", .expected = "e", .actual = "a", .tools = &.{} },
        .{ .path = "C:\\agent\\extensions\\todo.ts", .mirrors = pinned_extension, .digest_of = "bytes", .expected = "e", .actual = "a", .tools = &tools },
        .{ .path = "/agent/extensions/web.ts", .mirrors = pinned_extension, .digest_of = "bytes", .expected = "e", .actual = null, .tools = &web },
    };
    var buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try writeLine(&out, &.{});
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
    try writeLine(&out, drift[0..1]);
    try writeLine(&out, &drift);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Warning: 1 Pi file differs from what pz was reviewed against: catalog.ts. No tool is turned off for that. Details: "drift" in pz --inspect-pi-profile
        \\Warning: 3 Pi files differ from what pz was reviewed against: catalog.ts, todo.ts, web.ts. No tool is turned off for that. Details: "drift" in pz --inspect-pi-profile
        \\"
    ).expectEqual(out.buffered());
}
