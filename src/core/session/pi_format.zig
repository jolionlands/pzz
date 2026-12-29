//! pi's session file format: the JSONL container, the eleven entry types,
//! the v1 -> v3 migrations, the compaction and the per-cwd directory naming.
//!
//! pi keeps one session per file:
//!
//!   line 1  {"type":"session","version":3,"id":...,"timestamp":...,"cwd":...}
//!   line n  {"type":"<one of the eleven>","id":...,"parentId":...,"timestamp":...,...}
//!
//! The reference is pi 1.4.0 (`@earendil-works/pi-coding-agent`):
//! `docs/session-format.md` and `src/core/session-manager.ts`.
//!
//! Every entry is kept as the JSON object pi wrote it as. The typed
//! accessors below read the fields pz acts on; the object itself is never
//! pruned, so a read/rewrite cycle cannot lose a field - or an entry type -
//! that pz does not model.
const std = @import("std");
const iog = @import("iog");
const fs_secure = @import("../fs_secure.zig");
const json_depth = @import("json_depth.zig");
const pi_json = @import("pi_json.zig");
const spans = @import("json_spans.zig");
const FileLines = @import("file_lines.zig").Lines;
const api = @import("../providers/api.zig");

/// The version pz writes. pi reads 1, 2 and 3.
pub const current_version: u32 = 3;

/// The eleven entry types pi writes, plus `unknown` for a type pz does not
/// model. An `unknown` entry keeps its object verbatim.
pub const Kind = enum {
    message,
    thinking_level_change,
    model_change,
    compaction,
    branch_summary,
    custom,
    custom_message,
    label,
    session_info,
    /// Pi 1.4.0 `usage` bookkeeping entry (session-manager.js appendUsage).
    usage,
    /// Pi 1.4.0 `context_edit` entry (session-manager.js appendContextEdit).
    context_edit,
    unknown,

    /// The entry type of a parsed object, or `unknown`.
    pub fn ofType(t: []const u8) Kind {
        return std.meta.stringToEnum(Kind, t) orelse .unknown;
    }

    /// The type string pi writes for this kind.
    pub fn typeName(self: Kind) []const u8 {
        return switch (self) {
            .unknown => "unknown",
            else => @tagName(self),
        };
    }
};

/// The eleven entry types pi 1.4.0 writes, in the order pi's docs list them:
/// the nine of 0.85.1, then the `usage` and `context_edit` bookkeeping kinds.
pub const all_kinds = [_]Kind{
    .message,
    .thinking_level_change,
    .model_change,
    .compaction,
    .branch_summary,
    .custom,
    .custom_message,
    .label,
    .session_info,
    .usage,
    .context_edit,
};

/// The first line of a pi session file.
pub const Header = struct {
    /// The session id. pi writes a uuid without dashes.
    id: []const u8,
    /// The ISO-8601 UTC creation time.
    timestamp: []const u8,
    /// The working directory the session was started in.
    cwd: []const u8,
    /// The session this one was branched from, if any.
    parent_session: ?[]const u8,
    /// The format version the file was written in. `1` when the header
    /// carried no `version` field, which is how pi reads a v1 session.
    version: u32,
};

/// Keep malformed exclusion flags private. Pi permits an absent flag.
pub fn excludesBashContext(message: std.json.ObjectMap) bool {
    const role = message.get("role") orelse return false;
    if (role != .string or !std.mem.eql(u8, role.string, "bashExecution")) return false;
    return switch (message.get("excludeFromContext") orelse return false) {
        .null => false,
        .bool => |flag| flag,
        else => true,
    };
}

/// One entry of a pi session file.
pub const Entry = struct {
    /// The entry type.
    kind: Kind,
    /// Editable documents own every value. Read-only views can keep a native
    /// event array separately until the selected branch is known.
    obj: std.json.ObjectMap,
    /// Physical source line for diagnostics; not part of serialized JSON.
    source_line: usize = 0,
    /// Physical range, including the newline, for a streamed writer update.
    source_start: u32 = 0,
    source_len: u32 = 0,
    original: ?OriginalLine = null,
    packed_events: ?PackedEvents = null,

    pub const PackedEvents = struct {
        /// A metadata-only or unselected batch cannot be replayed as empty.
        raw: ?[]const u8,
        len: usize,
        offset: ?usize = null,
        hash: u64 = 0,

        /// Re-read at most one selected batch on the same open file, after
        /// branch selection, compaction and the complete-batch check.
        pub fn read(self: PackedEvents, alloc: std.mem.Allocator, file: std.Io.File) ![]u8 {
            const offset = self.offset orelse return error.ReadOnlySession;
            const bytes = try alloc.alloc(u8, self.len);
            errdefer alloc.free(bytes);
            if (try file.readPositionalAll(iog.get(), bytes, offset) != self.len or
                std.hash.Wyhash.hash(0, bytes) != self.hash) return error.SessionChanged;
            // Only feed validated bytes to the cursor, even when the
            // optimistic revision fingerprint agrees.
            try json_depth.checkPiRaw(bytes, 2);
            if (bytes.len < 2 or bytes[0] != '[' or bytes[bytes.len - 1] != ']') return error.MalformedSessionLine;
            return bytes;
        }
    };

    pub fn jsonSize(self: *const Entry, limit: usize) json_depth.Error!usize {
        const size = try json_depth.valueSize(.{ .object = self.obj }, 0, limit);
        const batch = self.packed_events orelse return size;
        // The object includes the two array delimiters. Charge all validated
        // bytes between them, including any noncanonical whitespace.
        const extra = batch.len - 2;
        if (extra > limit - size) return error.SessionTooLarge;
        return size + extra;
    }

    /// A field of the entry object.
    pub fn field(self: *const Entry, key: []const u8) ?std.json.Value {
        return self.obj.get(key);
    }

    /// A string field of the entry object.
    pub fn stringField(self: *const Entry, key: []const u8) ?[]const u8 {
        const v = self.obj.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// An integer field of the entry object.
    pub fn intField(self: *const Entry, key: []const u8) ?i64 {
        return getInt(self.obj, key);
    }

    /// A boolean field of the entry object.
    pub fn boolField(self: *const Entry, key: []const u8) ?bool {
        const v = self.obj.get(key) orelse return null;
        return switch (v) {
            .bool => |b| b,
            else => null,
        };
    }

    /// The entry id. Absent in a v1 file until the migration assigns one.
    pub fn id(self: *const Entry) ?[]const u8 {
        return self.stringField("id");
    }

    /// The parent entry id, or null for a root entry.
    pub fn parentId(self: *const Entry) ?[]const u8 {
        return self.stringField("parentId");
    }

    /// The entry timestamp.
    pub fn timestamp(self: *const Entry) ?[]const u8 {
        return self.stringField("timestamp");
    }

    /// The `AgentMessage` object of a `message` entry.
    pub fn messageObject(self: *const Entry) ?std.json.ObjectMap {
        const v = self.obj.get("message") orelse return null;
        return switch (v) {
            .object => |o| o,
            else => null,
        };
    }

    /// The role of the wrapped message: `user`, `assistant`, `toolResult`,
    /// `bashExecution`, `custom`, `branchSummary` or `compactionSummary`.
    pub fn messageRole(self: *const Entry) ?[]const u8 {
        const m = self.messageObject() orelse return null;
        const v = m.get("role") orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn excludedBash(self: *const Entry) bool {
        return excludesBashContext(self.messageObject() orelse return false);
    }

    /// The `content` array of the wrapped message.
    pub fn messageContent(self: *const Entry) ?std.json.Array {
        const m = self.messageObject() orelse return null;
        const v = m.get("content") orelse return null;
        return switch (v) {
            .array => |a| a,
            else => null,
        };
    }

    /// The summary a `compaction` entry carries.
    pub fn compactionSummary(self: *const Entry) ?[]const u8 {
        return self.stringField("summary");
    }

    /// The id of the first entry a `compaction` entry keeps.
    pub fn compactionFirstKeptEntryId(self: *const Entry) ?[]const u8 {
        return self.stringField("firstKeptEntryId");
    }

    /// The number of tokens the dropped part of a `compaction` entry held.
    pub fn compactionTokensBefore(self: *const Entry) ?i64 {
        return self.intField("tokensBefore");
    }

    /// The provider of a `model_change` entry.
    pub fn modelProvider(self: *const Entry) ?[]const u8 {
        return self.stringField("provider");
    }

    /// The model of a `model_change` entry.
    pub fn modelId(self: *const Entry) ?[]const u8 {
        return self.stringField("modelId");
    }

    /// The thinking level of a `thinking_level_change` entry.
    pub fn thinkingLevel(self: *const Entry) ?[]const u8 {
        return self.stringField("thinkingLevel");
    }

    /// The extension type of a `custom` or `custom_message` entry.
    pub fn customType(self: *const Entry) ?[]const u8 {
        return self.stringField("customType");
    }

    /// The entry a `label` entry names.
    pub fn labelTargetId(self: *const Entry) ?[]const u8 {
        return self.stringField("targetId");
    }

    /// The text of a `label` entry.
    pub fn labelText(self: *const Entry) ?[]const u8 {
        return self.stringField("label");
    }

    /// The session name of a `session_info` entry.
    pub fn sessionName(self: *const Entry) ?[]const u8 {
        return self.stringField("name");
    }

    /// The entry a `branch_summary` entry was made from.
    pub fn branchFromId(self: *const Entry) ?[]const u8 {
        return self.stringField("fromId");
    }

    /// The summary of a `branch_summary` entry.
    pub fn branchSummaryText(self: *const Entry) ?[]const u8 {
        return self.stringField("summary");
    }
};

/// Canonical lines need only their preceding whitespace and tail provenance.
/// Noncanonical lines also own their exact bytes and an independent baseline.
const OriginalLine = struct {
    before: []const u8,
    physical: []const u8,
    baseline: ?[]const u8,
    tail_anchor: ?[*]const u8 = null,

    /// Only exact canonical JSON followed by LF can always be regenerated.
    /// Compare the untrimmed line, including any CR. Other spellings need a
    /// detached pre-migration snapshot to detect edits to the decoded tree.
    fn capture(alloc: std.mem.Allocator, line: []const u8, value: std.json.Value, size: usize) !?[]const u8 {
        if (line.len == size and try equals(line, value)) return null;
        const bytes = try alloc.alloc(u8, size);
        var writer = std.Io.Writer.fixed(bytes);
        try pi_json.write(&writer, value, json_depth.max_depth);
        return bytes;
    }

    fn reusePhysical(self: OriginalLine, value: std.json.Value) !bool {
        const baseline = self.baseline orelse return false;
        return equals(baseline, value);
    }

    fn equals(bytes: []const u8, value: std.json.Value) !bool {
        var compare: Compare = .{ .expected = bytes };
        pi_json.write(&compare.writer, value, json_depth.max_depth) catch |err| switch (err) {
            error.WriteFailed => return false,
            else => return err,
        };
        return compare.at == bytes.len;
    }

    const Compare = struct {
        writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
        expected: []const u8,
        at: usize = 0,

        fn part(self: *Compare, bytes: []const u8) std.Io.Writer.Error!void {
            if (bytes.len > self.expected.len - self.at or
                !std.mem.eql(u8, bytes, self.expected[self.at..][0..bytes.len])) return error.WriteFailed;
            self.at += bytes.len;
        }

        fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Compare = @fieldParentPtr("writer", writer);
            if (data.len == 0) return 0;
            const start = self.at;
            for (data[0 .. data.len - 1]) |bytes| try self.part(bytes);
            for (0..splat) |_| try self.part(data[data.len - 1]);
            return self.at - start;
        }
    };
};

const header_fields = [_]struct { raw: []const u8, typed: []const u8 }{
    .{ .raw = "version", .typed = "version" },
    .{ .raw = "id", .typed = "id" },
    .{ .raw = "timestamp", .typed = "timestamp" },
    .{ .raw = "cwd", .typed = "cwd" },
    .{ .raw = "parentSession", .typed = "parent_session" },
};

// Preserve raw presence/type as well as its typed projection. Detach string
// bytes and rare compound fields so raw edits, including in-place mutations,
// cannot also mutate the creation snapshot.
const HeaderField = union(enum) {
    missing,
    scalar: std.json.Value,
    tree: []const u8,

    fn capture(alloc: std.mem.Allocator, raw: ?std.json.Value) ReadError!HeaderField {
        const value = raw orelse return .missing;
        switch (value) {
            .array, .object => {
                const size = try json_depth.valueSize(value, 0, max_session_bytes);
                const bytes = try alloc.alloc(u8, size);
                errdefer alloc.free(bytes);
                var writer = std.Io.Writer.fixed(bytes);
                pi_json.write(&writer, value, json_depth.max_depth) catch |err| switch (err) {
                    error.InvalidUtf8, error.InvalidNumber, error.InvalidSessionJson => return error.InvalidSessionJson,
                    error.Depth => return error.SessionJsonDepthExceeded,
                    else => |resource| return resource,
                };
                return .{ .tree = bytes };
            },
            .string => |text| return .{ .scalar = .{ .string = try alloc.dupe(u8, text) } },
            .number_string => |text| return .{ .scalar = .{ .number_string = try alloc.dupe(u8, text) } },
            else => return .{ .scalar = value },
        }
    }

    fn stringValue(self: HeaderField) ?[]const u8 {
        return switch (self) {
            .scalar => |value| if (value == .string) value.string else null,
            else => null,
        };
    }

    fn matches(self: HeaderField, raw: ?std.json.Value) ReadError!bool {
        const value = raw orelse return self == .missing;
        return switch (self) {
            .missing => false,
            .scalar => |before| blk: {
                if (std.meta.activeTag(before) != std.meta.activeTag(value)) break :blk false;
                break :blk switch (before) {
                    .null => true,
                    .bool => |v| v == value.bool,
                    .integer => |v| v == value.integer,
                    .float => |v| v == value.float,
                    .string => |v| std.mem.eql(u8, v, value.string),
                    .number_string => |v| std.mem.eql(u8, v, value.number_string),
                    .array, .object => return error.InvalidSessionJson,
                };
            },
            .tree => |bytes| OriginalLine.equals(bytes, value) catch |err| switch (err) {
                error.InvalidUtf8, error.InvalidNumber, error.InvalidSessionJson => return error.InvalidSessionJson,
                error.Depth => return error.SessionJsonDepthExceeded,
                else => |resource| return resource,
            },
        };
    }
};

/// Session storage: append-only blocks that are never resized in place.
///
/// A session read must request the same blocks in the same order regardless of
/// whether the backing allocator can extend an earlier block. std's arena grows
/// its single buffer through the child's resize, whose success is address- and
/// backend-dependent (notably Windows); `checkAllAllocationFailures` counts
/// allocations separately from resize/remap and cannot sweep such a reader.
/// Each request here is either a bump inside the current block or exactly one
/// fresh block. resize/remap may only advance the newest allocation inside the
/// block that already owns it, so no backing growth decision is observable.
pub const StableArena = struct {
    child: std.mem.Allocator,
    head: ?*Block = null,
    /// Bytes used in `head`, from the block's base address.
    end: usize = 0,

    const Block = struct {
        prev: ?*Block,
        size: usize,
    };
    /// Small requests share a block so ordinary sessions do not allocate one
    /// backing block per string or object field. The floor is a fixed constant,
    /// not a response to the backing allocator, so block boundaries stay
    /// deterministic.
    const block_floor: usize = 4096;
    /// std.json values need at most 8-byte alignment; 64 covers every Alignment
    /// value the allocator interface can express.
    const block_alignment: std.mem.Alignment = .@"64";
    var empty: [1]u8 align(64) = .{0};

    pub fn init(child: std.mem.Allocator) StableArena {
        return .{ .child = child };
    }

    pub fn deinit(self: *StableArena) void {
        var block = self.head;
        while (block) |current| {
            const prev = current.prev;
            const bytes: [*]u8 = @ptrCast(current);
            self.child.rawFree(bytes[0..current.size], block_alignment, @returnAddress());
            block = prev;
        }
        self.* = undefined;
    }

    pub fn allocator(self: *StableArena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }

    fn offset(alignment: std.mem.Alignment) usize {
        return std.mem.alignForward(usize, @sizeOf(Block), alignment.toByteUnits());
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *StableArena = @ptrCast(@alignCast(ctx));
        if (len == 0) return @ptrCast(&empty);
        if (self.head) |block| {
            const base = @intFromPtr(block);
            const aligned = std.math.add(usize, base + self.end, alignment.toByteUnits() - 1) catch return null;
            const start = (aligned & ~(alignment.toByteUnits() - 1)) - base;
            const next = std.math.add(usize, start, len) catch return null;
            if (next <= block.size) {
                self.end = next;
                return @ptrFromInt(base + start);
            }
        }
        const needed = std.math.add(usize, offset(alignment), len) catch return null;
        const size = @max(needed, block_floor);
        const memory = self.child.rawAlloc(size, block_alignment, ret_addr) orelse return null;
        const block: *Block = @ptrCast(@alignCast(memory));
        block.* = .{ .prev = self.head, .size = size };
        self.head = block;
        self.end = needed;
        return @ptrFromInt(@intFromPtr(block) + offset(alignment));
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const self: *StableArena = @ptrCast(@alignCast(ctx));
        const block = self.head orelse return false;
        const base = @intFromPtr(block);
        // Only the newest allocation can be extended or shrunk in place.
        if (@intFromPtr(memory.ptr) + memory.len != base + self.end) return false;
        const start = @intFromPtr(memory.ptr) - base;
        const next = std.math.add(usize, start, new_len) catch return false;
        if (next > block.size) return false;
        self.end = next;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (!resize(ctx, memory, alignment, new_len, ret_addr)) return null;
        return memory.ptr;
    }

    fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
};

test "pi session stable arena keeps blocks and adjusts only the newest slice" {
    const alloc = std.testing.allocator;
    var arena = StableArena.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const first = try a.alignedAlloc(u8, .@"64", 100);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(first.ptr) % 64);
    @memset(first, 0xa5);
    // The newest allocation may grow inside the block that already owns it.
    try std.testing.expect(a.rawResize(first, .@"64", 200, @returnAddress()));
    try std.testing.expect(a.rawResize(first.ptr[0..200], .@"64", 3000, @returnAddress()));
    // Growing past the block is refused; nothing is resized behind the caller.
    try std.testing.expect(!a.rawResize(first.ptr[0..3000], .@"64", 5000, @returnAddress()));

    const second = try a.alloc(u8, 8);
    try std.testing.expect(a.rawResize(second, .@"1", 16, @returnAddress()));
    // An older slice is never adjusted in place.
    try std.testing.expect(!a.rawResize(first.ptr[0..3000], .@"64", 3008, @returnAddress()));
    try std.testing.expectEqual(@as(u8, 0xa5), first[0]);

    const large = try a.alloc(u8, StableArena.block_floor + 1);
    @memset(large, 0x5a);
    try std.testing.expectEqual(@as(u8, 0xa5), first[0]);
    try std.testing.expectEqual(@as(u8, 0x5a), large[StableArena.block_floor]);
    try std.testing.expectEqual(@as(usize, 0), (try a.alloc(u8, 0)).len);
}

/// A Pi session stores the header and the entries in file order.
pub const Session = struct {
    /// The allocator the session's own memory came from.
    owner: std.mem.Allocator,
    /// Heap-stable so managed JSON arrays retain a valid allocator after this
    /// move-only Session is returned or moved. deinit exactly once; never copy
    /// and independently deinit an owning Session.
    arena: *StableArena,
    original_header: ?OriginalLine = null,
    original_tail: []const u8 = "",
    header: Header,
    /// Immutable typed projection at creation, before migrations or edits.
    /// The output resolver accepts either edit route and refuses conflicts.
    header_initial: ?Header = null,
    header_raw_initial: [header_fields.len]HeaderField = @splat(.missing),
    /// Retained header, including fields owned by other harnesses/extensions.
    header_obj: ?std.json.ObjectMap = null,
    /// The source fingerprint is mutable through a const document so a
    /// successful atomic publication can advance optimistic concurrency state.
    revision: *Revision,
    entries: std.ArrayListUnmanaged(Entry),
    by_id: std.StringHashMapUnmanaged(usize) = .empty,
    /// The version the file was written in.
    source_version: u32,
    /// True when a migration was applied to reach `current_version`.
    migrated: bool,
    /// A replay document owns the decoded values, but no source bytes for
    /// a lossless rewrite. It must never replace the durable document.
    replay_only: bool = false,

    /// The arena allocator the session's values live in.
    pub fn allocator(self: *Session) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn rememberHeader(self: *Session) ReadError!void {
        inline for (header_fields, 0..) |field, i| {
            const raw: ?std.json.Value = if (self.header_obj) |obj| obj.get(field.raw) else blk: {
                if (comptime std.mem.eql(u8, field.typed, "version")) break :blk .{ .integer = self.header.version };
                const text: ?[]const u8 = @field(self.header, field.typed);
                break :blk if (text) |value| .{ .string = value } else null;
            };
            self.header_raw_initial[i] = try HeaderField.capture(self.allocator(), raw);
        }
        self.header_initial = .{
            .version = self.header.version,
            .id = self.header_raw_initial[1].stringValue() orelse return error.NotPiSession,
            .timestamp = self.header_raw_initial[2].stringValue() orelse "",
            .cwd = self.header_raw_initial[3].stringValue() orelse "",
            .parent_session = self.header_raw_initial[4].stringValue(),
        };
    }

    /// Free everything the session holds.
    pub fn deinit(self: *Session) void {
        self.by_id.deinit(self.owner);
        self.entries.deinit(self.owner);
        self.arena.deinit();
        self.owner.destroy(self.arena);
        self.* = undefined;
    }

    /// The entry with the given id, if the session holds one.
    pub fn findEntry(self: *const Session, id: []const u8) ?*const Entry {
        const i = self.by_id.get(id) orelse return null;
        return &self.entries.items[i];
    }

    pub fn findEntryMut(self: *Session, id: []const u8) ?*Entry {
        const i = self.by_id.get(id) orelse return null;
        return &self.entries.items[i];
    }
};

pub const Revision = struct {
    hash: ?u64 = null,
};

/// The failures the reader reports. A file that cannot be read is an
/// error, never a silent reset.
pub const ReadError = json_depth.Error || error{
    /// The file has content but does not start with a session header.
    NotPiSession,
    /// The file has no content at all.
    EmptySessionFile,
    /// The file does not exist.
    FileNotFound,
    MalformedSessionLine,
    TornSessionLine,
    UnsupportedVersion,
    LegacySessionFormat,
    MissingEntryId,
    DuplicateEntryId,
    MissingParent,
    CyclicParentGraph,
    OutOfMemory,
    /// A baseline writer failure is not malformed source JSON.
    WriteFailed,
    LimitExceeded,
    ConflictingSessionHeader,
};

// ---------------------------------------------------------------------------
// the reader
// ---------------------------------------------------------------------------

/// Parse a pi session file.
///
/// Every nonblank line must be a complete object. Refuse a torn append or an
/// invalid graph before returning any projected history; reading never repairs
/// or rewrites the source file.
pub const Diagnostic = struct { line: usize = 0 };

pub fn parseSession(alloc: std.mem.Allocator, bytes: []const u8) ReadError!Session {
    var diagnostic: Diagnostic = .{};
    return parseSessionWithDiagnostic(alloc, bytes, &diagnostic);
}

/// Grow the entry list by allocating a fresh array and copying it. ArrayList's
/// own growth tries remap first, and whether the backing allocator can extend
/// the previous array in place is platform-dependent (notably on Windows). A
/// fixed doubling schedule keeps the request sequence a pure function of the
/// entry count, so allocation sweeps see the same blocks in every pass.
fn ensureEntryCapacity(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged(Entry), want: usize) error{OutOfMemory}!void {
    if (list.capacity >= want) return;
    var capacity: usize = if (list.capacity == 0) 8 else list.capacity;
    while (capacity < want) capacity = std.math.mul(usize, capacity, 2) catch return error.OutOfMemory;
    const next = try alloc.alloc(Entry, capacity);
    const len = list.items.len;
    @memcpy(next[0..len], list.items);
    alloc.free(list.allocatedSlice());
    list.items = next[0..len];
    list.capacity = next.len;
}

pub fn parseSessionWithDiagnostic(alloc: std.mem.Allocator, bytes: []const u8, diagnostic: *Diagnostic) ReadError!Session {
    return parseDocument(alloc, bytes, diagnostic, .editable);
}

/// Read the full graph for model history without keeping rewrite snapshots.
/// All decoded values are owned, so the input can be freed before projection.
pub fn parseReplay(alloc: std.mem.Allocator, bytes: []const u8, diagnostic: *Diagnostic) ReadError!Session {
    return parseDocument(alloc, bytes, diagnostic, .replay);
}

const ParseMode = enum { editable, replay, summary, selected };

/// File-backed reads validate every row before selecting the active context.
/// Only selected native batches need to survive a model read. General replay
/// views can select any branch, so those retain all batches.
pub fn parseFile(alloc: std.mem.Allocator, lines: *FileLines, diagnostic: *Diagnostic, comptime mode: ParseMode) !Session {
    if (mode == .editable) @compileError("editable reads require lossless line snapshots");
    diagnostic.* = .{};
    const session = try parseRows(alloc, "", lines, diagnostic, mode);
    session.revision.hash = lines.hash.final();
    return session;
}

fn parseDocument(alloc: std.mem.Allocator, bytes: []const u8, diagnostic: *Diagnostic, comptime mode: ParseMode) ReadError!Session {
    diagnostic.* = .{};
    if (bytes.len > max_session_bytes) return error.SessionTooLarge;
    if (bytes.len == 0) return error.EmptySessionFile;
    if (bytes[bytes.len - 1] != '\n') {
        diagnostic.line = std.mem.count(u8, bytes, "\n") + 1;
        return error.TornSessionLine;
    }
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    return parseRows(alloc, bytes, &lines, diagnostic, mode);
}

fn parseRows(alloc: std.mem.Allocator, bytes: []const u8, lines: anytype, diagnostic: *Diagnostic, comptime mode: ParseMode) !Session {
    const streamed = @TypeOf(lines) == *FileLines;
    const stable_arena = try alloc.create(StableArena);
    stable_arena.* = StableArena.init(alloc);
    var session = Session{
        .owner = alloc,
        .arena = stable_arena,
        .header = undefined,
        .revision = undefined,
        .entries = .empty,
        .source_version = current_version,
        .migrated = false,
        .replay_only = mode != .editable,
    };
    errdefer session.deinit();

    const arena = session.arena.allocator();
    session.revision = try arena.create(Revision);
    session.revision.* = .{};
    var header: ?Header = null;
    var first = true;

    var previous_end: usize = 0;
    while (true) {
        diagnostic.line += 1;
        const next = if (streamed) try lines.next() else lines.next();
        const line = next orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        // The numbers are kept as the text pi wrote them, so a rewrite
        // reproduces the file byte for byte: a cost of 0.000036 must not
        // come back as 3.6e-5.
        json_depth.checkPiRaw(trimmed, 0) catch |err| switch (err) {
            error.InvalidSessionJson => return error.MalformedSessionLine,
            else => return err,
        };
        // A million tiny deltas can expand into millions of hash maps. Keep
        // their syntax and depth checks above, but decode only the envelope
        // until projection has discarded compacted and off-branch batches.
        var packed_events: ?Entry.PackedEvents = null;
        var envelope: [4096]u8 = undefined;
        const input = input: {
            if (mode == .editable or first or trimmed.len < 1024) break :input trimmed;
            const batch = spans.nativeEvents(trimmed) orelse break :input trimmed;
            if (batch.len < 1024) break :input trimmed;
            const offset = @intFromPtr(batch.ptr) - @intFromPtr(trimmed.ptr);
            const len = trimmed.len - batch.len + 2;
            const buf = if (len <= envelope.len) envelope[0..len] else try arena.alloc(u8, len);
            @memcpy(buf[0 .. offset + 1], trimmed[0 .. offset + 1]);
            @memcpy(buf[offset + 1 ..], trimmed[offset + batch.len - 1 ..]);
            packed_events = .{
                .raw = if (mode == .replay) try arena.dupe(u8, batch) else null,
                .len = batch.len,
                .offset = if (mode == .selected) lines.start + (@intFromPtr(batch.ptr) - @intFromPtr(line.ptr)) else null,
                .hash = if (mode == .selected) std.hash.Wyhash.hash(0, batch) else 0,
            };
            break :input buf;
        };
        const value = pi_json.parseLeaky(arena, input, json_depth.piLimits(input.len, 0)) catch |err| switch (err) {
            error.InvalidUtf8, error.Syntax, error.UnexpectedEndOfInput => return error.MalformedSessionLine,
            else => |resource| return resource,
        };
        const obj = switch (value) {
            .object => |o| o,
            else => return error.MalformedSessionLine,
        };

        // The same pre-migration checks apply to every line in both modes,
        // including opaque fields, abandoned branches and compacted history.
        const baseline_size = try json_depth.valueSize(value, 0, max_session_bytes);
        const original: ?OriginalLine = if (mode == .editable) blk: {
            const start = @intFromPtr(line.ptr) - @intFromPtr(bytes.ptr);
            const end = start + line.len + 1;
            const baseline = OriginalLine.capture(arena, line, value, baseline_size) catch |err| switch (err) {
                error.InvalidUtf8, error.InvalidNumber, error.InvalidSessionJson => return error.MalformedSessionLine,
                error.Depth => return error.SessionJsonDepthExceeded,
                else => |other| return other,
            };
            const before: []const u8 = if (start > previous_end) try arena.dupe(u8, bytes[previous_end..start]) else "";
            const physical: []const u8 = if (baseline != null) try arena.dupe(u8, bytes[start..end]) else "";
            previous_end = end;
            break :blk .{ .before = before, .physical = physical, .baseline = baseline };
        } else null;
        if (first) {
            session.original_header = original;
            first = false;
            const t = getString(obj, "type") orelse {
                if (obj.contains("data") and obj.contains("version")) return error.LegacySessionFormat;
                return error.NotPiSession;
            };
            if (!std.mem.eql(u8, t, "session")) return error.NotPiSession;
            const id = getString(obj, "id") orelse return error.NotPiSession;
            const version: u32 = if (obj.contains("version"))
                std.math.cast(u32, getInt(obj, "version") orelse return error.UnsupportedVersion) orelse return error.UnsupportedVersion
            else
                1;
            if (version < 1 or version > current_version) return error.UnsupportedVersion;
            header = Header{
                .id = id,
                .timestamp = getString(obj, "timestamp") orelse "",
                .cwd = getString(obj, "cwd") orelse "",
                .parent_session = getString(obj, "parentSession"),
                .version = version,
            };
            session.header_obj = obj;
            continue;
        }

        const kind = getString(obj, "type") orelse return error.MalformedSessionLine;
        if (std.mem.eql(u8, kind, "session")) return error.MalformedSessionLine;
        try ensureEntryCapacity(alloc, &session.entries, session.entries.items.len + 1);
        session.entries.appendAssumeCapacity(.{
            .kind = Kind.ofType(kind),
            .obj = obj,
            .source_line = diagnostic.line,
            .source_start = if (streamed) @intCast(lines.start) else 0,
            .source_len = if (streamed) @intCast(line.len + 1) else 0,
            .original = original,
            .packed_events = packed_events,
        });
    }

    session.header = header orelse return error.NotPiSession;
    if (mode == .editable and previous_end < bytes.len) {
        session.original_tail = try arena.dupe(u8, bytes[previous_end..]);
        // Only this source endpoint may claim the tail. The arena pointer
        // remains stable when appending entries moves the backing array.
        const endpoint = if (session.entries.items.len == 0)
            &session.original_header.?
        else
            &session.entries.items[session.entries.items.len - 1].original.?;
        endpoint.tail_anchor = session.original_tail.ptr;
    }
    try session.rememberHeader();
    session.source_version = session.header.version;
    try migrateSession(&session);
    try validateDiagnostic(&session, diagnostic);
    for (session.entries.items, 0..) |*entry, i| {
        try session.by_id.put(alloc, entry.id().?, i);
    }
    return session;
}

/// Verify the retained tree independently of the selected/compacted view.
pub fn validate(session: *const Session) ReadError!void {
    var diagnostic: Diagnostic = .{};
    return validateDiagnostic(session, &diagnostic);
}

/// Check the complete original trees, even opaque fields and inactive branches.
/// Mutable/programmatic sessions must pass this before recursive serialization.
pub fn validateJson(session: *const Session) ReadError!void {
    var diagnostic: Diagnostic = .{};
    try validateJsonDiagnostic(session, &diagnostic);
}

pub fn validateJsonDiagnostic(session: *const Session, diagnostic: *Diagnostic) ReadError!void {
    diagnostic.line = 1;
    var header = try headerObject(session.owner, session);
    defer header.deinit(session.owner);
    try validateJsonLimit(session, header, diagnostic, max_session_bytes);
}

fn validateJsonLimit(session: *const Session, header: std.json.ObjectMap, diagnostic: *Diagnostic, limit: usize) json_depth.Error!void {
    var remaining = limit;
    diagnostic.line = 1;
    remaining -= try json_depth.valueSize(.{ .object = header }, 0, remaining);
    for (session.entries.items) |entry| {
        diagnostic.line = entry.source_line;
        remaining -= try entry.jsonSize(remaining);
    }
}

fn validateDiagnostic(session: *const Session, diagnostic: *Diagnostic) ReadError!void {
    var remaining = max_session_bytes;
    diagnostic.line = 1;
    var header = try headerObject(session.owner, session);
    defer header.deinit(session.owner);
    remaining -= try json_depth.valueSize(.{ .object = header }, 0, remaining);
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    defer index.deinit(session.owner);
    for (session.entries.items, 0..) |*entry, i| {
        diagnostic.line = entry.source_line;
        remaining -= try entry.jsonSize(remaining);
        const id = entry.id() orelse return error.MissingEntryId;
        if (id.len == 0) return error.MissingEntryId;
        const item = try index.getOrPut(session.owner, id);
        if (item.found_existing) return error.DuplicateEntryId;
        item.value_ptr.* = i;
        const parent = entry.field("parentId") orelse return error.MissingParent;
        switch (parent) {
            .null => {},
            .string => |s| if (s.len == 0) return error.MissingParent,
            else => return error.MissingParent,
        }
    }
    for (session.entries.items) |*entry| {
        diagnostic.line = entry.source_line;
        if (entry.parentId()) |id| {
            if (!index.contains(id)) return error.MissingParent;
        }
    }
    const marks = try session.owner.alloc(u8, session.entries.items.len);
    defer session.owner.free(marks);
    @memset(marks, 0);
    for (session.entries.items, 0..) |_, start| {
        var current: ?usize = start;
        while (current) |i| {
            diagnostic.line = session.entries.items[i].source_line;
            if (marks[i] == 2) break;
            if (marks[i] == 1) return error.CyclicParentGraph;
            marks[i] = 1;
            current = if (session.entries.items[i].parentId()) |id| index.get(id) else null;
        }
        current = start;
        while (current) |i| {
            if (marks[i] != 1) break;
            marks[i] = 2;
            current = if (session.entries.items[i].parentId()) |id| index.get(id) else null;
        }
    }
}

/// The largest pi session file pz reads into memory.
pub const max_session_bytes: usize = json_depth.max_bytes;

/// Read and parse a pi session file from `dir`.
pub fn readSessionFile(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) !Session {
    var file = @import("append_log.zig").openRead(alloc, dir, name) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return err,
    };
    defer file.close(iog.get());
    const bytes = try iog.readFileAllocHandle(alloc, file, max_session_bytes);
    defer alloc.free(bytes);
    return parseSession(alloc, bytes);
}

// ---------------------------------------------------------------------------
// the migrations
// ---------------------------------------------------------------------------

/// Bring a session up to `current_version`.
///
/// pi reads a v1 session by adding an id and a linear parent chain to every
/// entry and turning a compaction's `firstKeptEntryIndex` into a
/// `firstKeptEntryId`. pi then renames the `hookMessage` role to `custom`.
/// pz does the same, in memory: reading a session never rewrites the file.
pub fn migrateSession(session: *Session) ReadError!void {
    if (session.source_version < 1 or session.source_version > current_version) return error.UnsupportedVersion;
    if (session.source_version >= current_version) return;
    if (session.source_version < 2) try migrateV1ToV2(session);
    if (session.source_version < 3) try migrateV2ToV3(session);
    session.header.version = current_version;
    session.migrated = true;
}

/// The v1 -> v2 step: give every entry an id and a linear parent, and turn
/// a compaction's `firstKeptEntryIndex` into a `firstKeptEntryId`.
fn migrateV1ToV2(session: *Session) ReadError!void {
    const alloc = session.allocator();
    var used: std.StringHashMapUnmanaged(void) = .empty;
    // The map's own memory comes from the session's allocator; its keys are
    // the ids, which live in the arena.
    defer used.deinit(session.owner);

    var prev_id: ?[]const u8 = null;
    for (session.entries.items, 0..) |*entry, index| {
        const id = try generateEntryId(alloc, session.owner, &used, index);
        try entry.obj.put(alloc, "id", .{ .string = id });
        try entry.obj.put(alloc, "parentId", if (prev_id) |p| .{ .string = p } else .null);
        prev_id = id;

        if (entry.kind != .compaction) continue;
        const index_value = entry.intField("firstKeptEntryIndex") orelse continue;
        _ = entry.obj.orderedRemove("firstKeptEntryIndex");
        // pi indexes the whole file, the header included, so index 1 is the
        // first entry after the header.
        if (index_value < 1) continue;
        const target = index_value - 1;
        if (target >= session.entries.items.len) continue;
        const target_id = session.entries.items[@intCast(target)].id() orelse continue;
        try entry.obj.put(alloc, "firstKeptEntryId", .{ .string = target_id });
    }
}

/// The v2 -> v3 step: the `hookMessage` role became `custom`.
fn migrateV2ToV3(session: *Session) ReadError!void {
    const alloc = session.allocator();
    for (session.entries.items) |*entry| {
        if (entry.kind != .message) continue;
        const message = entry.obj.getPtr("message") orelse continue;
        const obj = switch (message.*) {
            .object => |*o| o,
            else => continue,
        };
        const role = getString(obj.*, "role") orelse continue;
        if (!std.mem.eql(u8, role, "hookMessage")) continue;
        try obj.put(alloc, "role", .{ .string = "custom" });
    }
}

/// A fresh entry id: eight hex digits, the shape pi writes.
///
/// pi draws them at random. pz derives them from a seed instead, so a
/// session pz writes is reproducible.
pub fn entryIdAlloc(alloc: std.mem.Allocator, seed: u64) ![]const u8 {
    var buf: [8]u8 = undefined;
    var h = std.hash.Wyhash.init(0x5eed);
    h.update(std.mem.asBytes(&seed));
    const digest = h.final();
    _ = std.fmt.bufPrint(&buf, "{x:0>8}", .{digest & 0xffff_ffff}) catch unreachable;
    return alloc.dupe(u8, &buf);
}

/// A fresh entry id for a migrated entry.
///
/// pi draws eight random hex digits. pz derives them from the entry's
/// position instead, so a migration is reproducible: the same file always
/// migrates to the same session.
fn generateEntryId(
    alloc: std.mem.Allocator,
    map_alloc: std.mem.Allocator,
    used: *std.StringHashMapUnmanaged(void),
    index: usize,
) ReadError![]const u8 {
    var salt: u64 = 0;
    while (salt < 64) : (salt += 1) {
        const id = try entryIdAlloc(alloc, (@as(u64, index) << 8) | salt);
        const gop = try used.getOrPut(map_alloc, id);
        if (gop.found_existing) continue;
        gop.value_ptr.* = {};
        return id;
    }
    return error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// the writer
// ---------------------------------------------------------------------------

/// Serialize a session to the bytes pi writes.
///
/// The header comes first, then the entries in order, one JSON object per
/// line. Every entry keeps the key order it was read with, so a read and a
/// rewrite produce the same bytes.
pub fn writeSessionAlloc(alloc: std.mem.Allocator, session: *const Session) ![]u8 {
    return writeSessionAllocLimit(alloc, session, max_session_bytes);
}

fn writeSessionAllocLimit(alloc: std.mem.Allocator, session: *const Session, limit: usize) ![]u8 {
    if (session.replay_only) return error.ReadOnlySession;
    var diagnostic: Diagnostic = .{};
    var header = try headerObject(alloc, session);
    defer header.deinit(alloc);
    try validateJsonLimit(session, header, &diagnostic, limit);
    // Measure before allocating the output. A per-entry ceiling alone would
    // permit a session that its own 256 MiB reader cannot reload.
    var remaining = limit;
    try chargeLine(&remaining, .{ .object = header }, session.original_header);
    const tail = retainedOriginalTail(session);
    var tail_written = false;
    for (session.entries.items) |entry| {
        if (!tail_written and entry.original == null) {
            try chargeBytes(&remaining, tail.len);
            tail_written = true;
        }
        try chargeLine(&remaining, .{ .object = entry.obj }, entry.original);
    }
    if (!tail_written) try chargeBytes(&remaining, tail.len);
    const bytes = try alloc.alloc(u8, limit - remaining);
    errdefer alloc.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    try writeLine(&out, .{ .object = header }, session.original_header);
    tail_written = false;
    for (session.entries.items) |entry| {
        if (!tail_written and entry.original == null) {
            try out.writeAll(tail);
            tail_written = true;
        }
        try writeLine(&out, .{ .object = entry.obj }, entry.original);
    }
    if (!tail_written) try out.writeAll(tail);
    return bytes;
}

// A tail belongs to the physical source endpoint, not to arbitrary shallow
// prefix views (notably checkpoint reconstruction after later appends).
fn retainedOriginalTail(session: *const Session) []const u8 {
    const tail = session.original_tail;
    if (tail.len == 0) return tail;
    if (session.original_header) |raw| {
        if (raw.tail_anchor == tail.ptr) return tail;
    }
    for (session.entries.items) |entry| {
        if (entry.original) |raw| {
            if (raw.tail_anchor == tail.ptr) return tail;
        }
    }
    return "";
}

test "session depth: writer caps the entire serialized session including header and newlines" {
    const alloc = std.testing.allocator;
    var session = try initSession(alloc, .{ .id = "s", .cwd = "synthetic", .timestamp = "", .parent_session = null, .version = 3 });
    defer session.deinit();
    const arena = session.allocator();
    try appendEntry(&session, try newCustom(arena, "a", null, "", "plugin", .{ .string = "\n\x00" }));
    const raw = try writeSessionAlloc(alloc, &session);
    defer alloc.free(raw);
    const exact = try writeSessionAllocLimit(alloc, &session, raw.len);
    defer alloc.free(exact);
    try std.testing.expect(std.mem.eql(u8, raw, exact));
    if (writeSessionAllocLimit(alloc, &session, raw.len - 1)) |oversized| {
        alloc.free(oversized);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.SessionTooLarge, err);
}

// Resolve the header ONCE for validation/measurement/emission. Relative to the
// creation snapshot, raw-only edits survive and typed-only edits are overlaid.
// Two different edits to the same field are an error, never a chosen winner.
fn headerObject(alloc: std.mem.Allocator, session: *const Session) ReadError!std.json.ObjectMap {
    var obj = try newObjectMap(alloc);
    errdefer obj.deinit(alloc);
    if (session.header_obj) |raw| {
        var it = raw.iterator();
        while (it.next()) |kv| try obj.put(alloc, kv.key_ptr.*, kv.value_ptr.*);
    }
    const initial = session.header_initial orelse session.header;
    const building = session.header_obj == null or (session.original_header == null and !session.replay_only);
    if (building and !obj.contains("type")) try obj.put(alloc, "type", .{ .string = "session" });
    if (session.header.version != initial.version) {
        const identical = if (getInt(obj, "version")) |raw| raw == session.header.version else false;
        if ((!building or obj.contains("version")) and !identical and !try session.header_raw_initial[0].matches(obj.get("version"))) return error.ConflictingSessionHeader;
        if (!identical) try obj.put(alloc, "version", .{ .integer = session.header.version });
    } else if (building and !obj.contains("version")) try obj.put(alloc, "version", .{ .integer = session.header.version });
    inline for (header_fields[1..], 1..) |field, i| {
        const before: ?[]const u8 = @field(initial, field.typed);
        const after: ?[]const u8 = @field(session.header, field.typed);
        if (!sameHeaderString(before, after)) {
            const identical = if (after) |text|
                if (getString(obj, field.raw)) |raw| std.mem.eql(u8, raw, text) else false
            else
                if (obj.get(field.raw)) |raw| raw == .null else true;
            if ((!building or obj.contains(field.raw)) and !identical and !try session.header_raw_initial[i].matches(obj.get(field.raw))) return error.ConflictingSessionHeader;
            if (!identical) {
                if (after) |text| {
                    try obj.put(alloc, field.raw, .{ .string = text });
                } else _ = obj.orderedRemove(field.raw);
            }
        } else if (building and !obj.contains(field.raw)) {
            if (after) |text| try obj.put(alloc, field.raw, .{ .string = text });
        }
    }
    if (!std.mem.eql(u8, getString(obj, "type") orelse return error.NotPiSession, "session")) return error.NotPiSession;
    if ((getString(obj, "id") orelse return error.NotPiSession).len == 0) return error.NotPiSession;
    if ((getInt(obj, "version") orelse return error.UnsupportedVersion) != current_version) return error.UnsupportedVersion;
    return obj;
}

fn sameHeaderString(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |text| return if (b) |other| std.mem.eql(u8, text, other) else false;
    return b == null;
}

fn chargeBytes(remaining: *usize, size: usize) error{SessionTooLarge}!void {
    if (size > remaining.*) return error.SessionTooLarge;
    remaining.* -= size;
}

fn chargeLine(remaining: *usize, value: std.json.Value, original: ?OriginalLine) !void {
    if (original) |raw| {
        try chargeBytes(remaining, raw.before.len);
        if (try raw.reusePhysical(value)) return chargeBytes(remaining, raw.physical.len);
    }
    const size = try json_depth.valueSize(value, 0, remaining.*);
    try chargeBytes(remaining, size);
    try chargeBytes(remaining, 1);
}

fn writeLine(w: *std.Io.Writer, value: std.json.Value, original: ?OriginalLine) !void {
    if (original) |raw| {
        try w.writeAll(raw.before);
        if (try raw.reusePhysical(value)) return w.writeAll(raw.physical);
    }
    try pi_json.write(w, value, json_depth.max_depth);
    try w.writeByte('\n');
}

/// Write the session bytes to `dir/name`.
pub fn writeSessionFile(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var file = try fs_secure.createConfined(dir, name, .{ .read = false, .truncate = true });
    defer file.close(iog.get());
    try iog.fileWriteAll(file, bytes);
    try file.sync(iog.get());
}

/// True when the session holds a user or assistant message (Pi 1.4.0
/// `_hasConversation`, session-manager.js): pi creates the file only then.
pub fn hasAssistant(session: *const Session) bool {
    for (session.entries.items) |*entry| {
        if (entry.kind != .message) continue;
        const role = entry.messageRole() orelse continue;
        if (std.mem.eql(u8, role, "assistant") or std.mem.eql(u8, role, "user")) return true;
    }
    return false;
}

/// Write the session to `dir/name`.
///
/// Returns false and writes nothing when the session holds no assistant
/// message: pi creates the file only after the first reply.
pub fn writeSessionFileWithheld(
    dir: std.Io.Dir,
    name: []const u8,
    bytes: []const u8,
    session: *const Session,
) !bool {
    if (!hasAssistant(session)) return false;
    try writeSessionFile(dir, name, bytes);
    return true;
}

// ---------------------------------------------------------------------------
// building a session
// ---------------------------------------------------------------------------

/// Start an empty session.
pub fn initSession(alloc: std.mem.Allocator, header: Header) !Session {
    const stable_arena = try alloc.create(StableArena);
    stable_arena.* = StableArena.init(alloc);
    var session = Session{
        .owner = alloc,
        .arena = stable_arena,
        .header = undefined,
        .revision = undefined,
        .entries = .empty,
        .source_version = current_version,
        .migrated = false,
    };
    errdefer session.deinit();
    const arena = session.arena.allocator();
    session.revision = try arena.create(Revision);
    session.revision.* = .{};
    session.header = Header{
        .id = try arena.dupe(u8, header.id),
        .timestamp = try arena.dupe(u8, header.timestamp),
        .cwd = try arena.dupe(u8, header.cwd),
        .parent_session = if (header.parent_session) |p| try arena.dupe(u8, p) else null,
        .version = current_version,
    };
    try session.rememberHeader();
    return session;
}

/// Add an entry to a session.
///
/// The entry must be built with the session's own arena
/// (`session.allocator()`), so that the session owns it and frees it with
/// the rest.
pub fn appendEntry(session: *Session, entry: Entry) !void {
    try json_depth.checkValue(.{ .object = entry.obj }, 0);
    const id = entry.id() orelse return error.MissingEntryId;
    try ensureEntryCapacity(session.owner, &session.entries, session.entries.items.len + 1);
    const item = try session.by_id.getOrPut(session.owner, id);
    if (item.found_existing) return error.DuplicateEntryId;
    item.value_ptr.* = session.entries.items.len;
    session.entries.appendAssumeCapacity(entry);
}

/// The base fields every entry carries, in pi's order.
fn putBase(alloc: std.mem.Allocator, obj: *std.json.ObjectMap, kind: Kind, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8) !void {
    try obj.put(alloc, "type", .{ .string = kind.typeName() });
    try obj.put(alloc, "id", .{ .string = id });
    try obj.put(alloc, "parentId", if (parent_id) |p| .{ .string = p } else .null);
    try obj.put(alloc, "timestamp", .{ .string = timestamp });
}

/// An empty JSON object.
pub fn newObjectMap(alloc: std.mem.Allocator) !std.json.ObjectMap {
    return std.json.ObjectMap.init(alloc, &.{}, &.{});
}

/// A `message` entry. The message object is the one pi holds: its `role`
/// and its `content`.
pub fn newMessage(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, message: std.json.ObjectMap) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .message, id, parent_id, timestamp);
    try obj.put(alloc, "message", .{ .object = message });
    return .{ .kind = .message, .obj = obj };
}

/// Pi 1.4.0's `SystemMessage`: the system role's session message.
///
/// The file holds the message the way pi wrote it: the `content`, the named
/// `sections` map (a null value removes a section), the `toolsAdded`
/// declarations, the `toolsRemoved` names and the message time in ms.
pub const SystemMessage = struct {
    /// The message content (Pi's `content`).
    content: []const u8 = "",
    /// The named prompt sections, in order. A null text removes the section.
    sections: []const api.Section = &.{},
    /// The tools the message declares.
    tools_added: []const api.Tool = &.{},
    /// The tools the message removes.
    tools_removed: []const api.ToolRef = &.{},
    /// The message time in milliseconds.
    timestamp_ms: i64 = 0,
};

/// A `message` entry whose role is `system`.
///
/// The sections are written as pi's `sections` map: the text of a section, or
/// `null` when the section is removed. The tools are written as pi's
/// `toolsAdded` declarations (`name`, `description` and the parameter schema)
/// and the removals as `toolsRemoved` (`{"name":...}`).
pub fn newSystemMessage(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, message: SystemMessage) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .message, id, parent_id, timestamp);
    var body: std.json.ObjectMap = try newObjectMap(alloc);
    try body.put(alloc, "role", .{ .string = "system" });
    try body.put(alloc, "content", .{ .string = message.content });
    if (message.sections.len > 0) {
        var sections: std.json.ObjectMap = try newObjectMap(alloc);
        for (message.sections) |section| {
            try sections.put(alloc, section.name, if (section.text) |text| .{ .string = text } else .null);
        }
        try body.put(alloc, "sections", .{ .object = sections });
    }
    if (message.tools_added.len > 0) {
        var tools: std.json.Array = .init(alloc);
        for (message.tools_added) |tool| {
            var decl: std.json.ObjectMap = try newObjectMap(alloc);
            try decl.put(alloc, "name", .{ .string = tool.name });
            try decl.put(alloc, "description", .{ .string = tool.desc });
            if (tool.schema.len > 0) {
                const parameters = try pi_json.parseLeaky(alloc, tool.schema, json_depth.piLimits(tool.schema.len, 0));
                try decl.put(alloc, "parameters", parameters);
            }
            try tools.append(.{ .object = decl });
        }
        try body.put(alloc, "toolsAdded", .{ .array = tools });
    }
    if (message.tools_removed.len > 0) {
        var removed: std.json.Array = .init(alloc);
        for (message.tools_removed) |ref| {
            var entry: std.json.ObjectMap = try newObjectMap(alloc);
            try entry.put(alloc, "name", .{ .string = ref.name });
            try removed.append(.{ .object = entry });
        }
        try body.put(alloc, "toolsRemoved", .{ .array = removed });
    }
    try body.put(alloc, "timestamp", .{ .integer = message.timestamp_ms });
    try obj.put(alloc, "message", .{ .object = body });
    return .{ .kind = .message, .obj = obj };
}

/// The system message a `message` entry holds, or null when the entry holds
/// another role.
///
/// A null content is the empty string: Pi 1.4.0 replays a system message with
/// no content as `content: ""` (session-manager.js:170-171). Everything the
/// result holds is owned by `alloc`; free it with `freeSystemMessage`.
pub fn systemMessage(alloc: std.mem.Allocator, entry: *const Entry) !?SystemMessage {
    const message = entry.messageObject() orelse return null;
    const role = getString(message, "role") orelse return null;
    if (!std.mem.eql(u8, role, "system")) return null;

    var out: SystemMessage = .{};
    switch (message.get("content") orelse .null) {
        .string => |text| out.content = try alloc.dupe(u8, text),
        else => out.content = try alloc.dupe(u8, ""),
    }
    errdefer freeSystemMessage(alloc, out);

    if (message.get("sections")) |value| switch (value) {
        .object => |sections| {
            var list: std.ArrayListUnmanaged(api.Section) = .empty;
            errdefer {
                for (list.items) |section| {
                    alloc.free(section.name);
                    if (section.text) |text| alloc.free(text);
                }
                list.deinit(alloc);
            }
            var fields = sections.iterator();
            while (fields.next()) |kv| {
                const text: ?[]const u8 = switch (kv.value_ptr.*) {
                    .string => |s| s,
                    else => null,
                };
                try list.append(alloc, .{
                    .name = try alloc.dupe(u8, kv.key_ptr.*),
                    .text = if (text) |owned| try alloc.dupe(u8, owned) else null,
                });
            }
            out.sections = try list.toOwnedSlice(alloc);
        },
        else => {},
    };

    if (message.get("toolsAdded")) |value| switch (value) {
        .array => |tools| {
            var list: std.ArrayListUnmanaged(api.Tool) = .empty;
            errdefer {
                for (list.items) |tool| {
                    alloc.free(tool.name);
                    alloc.free(tool.desc);
                    alloc.free(tool.schema);
                }
                list.deinit(alloc);
            }
            for (tools.items) |item| {
                const tool = switch (item) {
                    .object => |o| o,
                    else => continue,
                };
                const name = getString(tool, "name") orelse continue;
                const description = getString(tool, "description") orelse "";
                var schema: []const u8 = "";
                var writer: std.Io.Writer.Allocating = .init(alloc);
                defer writer.deinit();
                if (tool.get("parameters")) |parameters| {
                    try pi_json.write(&writer.writer, parameters, json_depth.max_depth);
                    schema = writer.written();
                }
                try list.append(alloc, .{
                    .name = try alloc.dupe(u8, name),
                    .desc = try alloc.dupe(u8, description),
                    .schema = try alloc.dupe(u8, schema),
                });
            }
            out.tools_added = try list.toOwnedSlice(alloc);
        },
        else => {},
    };

    if (message.get("toolsRemoved")) |value| switch (value) {
        .array => |removed| {
            var list: std.ArrayListUnmanaged(api.ToolRef) = .empty;
            errdefer {
                for (list.items) |ref| alloc.free(ref.name);
                list.deinit(alloc);
            }
            for (removed.items) |item| {
                const ref = switch (item) {
                    .object => |o| o,
                    else => continue,
                };
                const name = getString(ref, "name") orelse continue;
                try list.append(alloc, .{ .name = try alloc.dupe(u8, name) });
            }
            out.tools_removed = try list.toOwnedSlice(alloc);
        },
        else => {},
    };

    if (message.contains("timestamp")) {
        // The reader keeps the number's lexeme, so the value may be text.
        out.timestamp_ms = getInt(message, "timestamp") orelse 0;
    }
    return out;
}

/// Free a system message `systemMessage` returned.
pub fn freeSystemMessage(alloc: std.mem.Allocator, message: SystemMessage) void {
    alloc.free(message.content);
    for (message.sections) |section| {
        alloc.free(section.name);
        if (section.text) |text| alloc.free(text);
    }
    alloc.free(message.sections);
    for (message.tools_added) |tool| {
        alloc.free(tool.name);
        alloc.free(tool.desc);
        alloc.free(tool.schema);
    }
    alloc.free(message.tools_added);
    for (message.tools_removed) |ref| alloc.free(ref.name);
    alloc.free(message.tools_removed);
}

/// A `model_change` entry.
pub fn newModelChange(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, provider: []const u8, model_id: []const u8) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .model_change, id, parent_id, timestamp);
    try obj.put(alloc, "provider", .{ .string = provider });
    try obj.put(alloc, "modelId", .{ .string = model_id });
    return .{ .kind = .model_change, .obj = obj };
}

/// A `thinking_level_change` entry.
pub fn newThinkingLevelChange(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, level: []const u8) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .thinking_level_change, id, parent_id, timestamp);
    try obj.put(alloc, "thinkingLevel", .{ .string = level });
    return .{ .kind = .thinking_level_change, .obj = obj };
}

/// A `compaction` entry that keeps `first_kept_entry_id` and the entries
/// after it.
pub fn newCompaction(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, summary: []const u8, first_kept_entry_id: ?[]const u8, tokens_before: ?i64) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .compaction, id, parent_id, timestamp);
    try obj.put(alloc, "summary", .{ .string = summary });
    if (first_kept_entry_id) |kept| try obj.put(alloc, "firstKeptEntryId", .{ .string = kept });
    if (tokens_before) |tokens| try obj.put(alloc, "tokensBefore", .{ .integer = tokens });
    return .{ .kind = .compaction, .obj = obj };
}

/// Pi 1.4.0 appendCompaction (session-manager.js:885-896): `firstKeptEntryId ?? id`, and an
/// optional `systemMessage` whose `timestamp` is the entry timestamp in ms. `system_message` is
/// the message object without a timestamp.
pub fn newCompactionWithSystem(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, summary: []const u8, first_kept_entry_id: ?[]const u8, tokens_before: ?i64, system_message: ?std.json.ObjectMap) !Entry {
    var entry = try newCompaction(alloc, id, parent_id, timestamp, summary, first_kept_entry_id orelse id, tokens_before);
    if (system_message) |source| try putSystemMessage(alloc, &entry.obj, timestamp, source);
    return entry;
}

/// Add the `systemMessage` of a compaction entry: the complete prompt and tool state at the
/// boundary, with `timestamp` = `new Date(entry.timestamp).getTime()`.
///
/// Pi spreads the field after every other key, so a caller that writes `details`, `usage`
/// and `fromHook` afterwards must call this last to keep Pi's key order.
pub fn putSystemMessage(alloc: std.mem.Allocator, obj: *std.json.ObjectMap, timestamp: []const u8, system_message: std.json.ObjectMap) !void {
    var message = try system_message.clone(alloc);
    try message.put(alloc, "timestamp", .{ .integer = isoToUnixMs(timestamp) orelse 0 });
    try obj.put(alloc, "systemMessage", .{ .object = message });
}

/// Pi 1.4.0 appendUsage: `{type:"usage",id,parentId,timestamp,kind,provider,model,usage,note?}`.
pub fn newUsage(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, kind: []const u8, provider: []const u8, model: []const u8, usage: std.json.Value, note: ?[]const u8) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .usage, id, parent_id, timestamp);
    try obj.put(alloc, "kind", .{ .string = kind });
    try obj.put(alloc, "provider", .{ .string = provider });
    try obj.put(alloc, "model", .{ .string = model });
    try obj.put(alloc, "usage", usage);
    if (note) |n| try obj.put(alloc, "note", .{ .string = n });
    return .{ .kind = .usage, .obj = obj };
}

/// Pi 1.4.0 appendContextEdit: `replacement` is null or an object with `content`.
pub fn newContextEdit(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, target_id: []const u8, replacement: ?std.json.Value) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .context_edit, id, parent_id, timestamp);
    try obj.put(alloc, "targetId", .{ .string = target_id });
    try obj.put(alloc, "replacement", replacement orelse .null);
    return .{ .kind = .context_edit, .obj = obj };
}

/// A `branch_summary` entry.
pub fn newBranchSummary(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, from_id: []const u8, summary: []const u8) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .branch_summary, id, parent_id, timestamp);
    try obj.put(alloc, "fromId", .{ .string = from_id });
    try obj.put(alloc, "summary", .{ .string = summary });
    return .{ .kind = .branch_summary, .obj = obj };
}

/// A `custom` entry: an extension's own payload.
pub fn newCustom(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, custom_type: []const u8, data: ?std.json.Value) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    // pi writes the payload of an extension entry before the base fields.
    try obj.put(alloc, "type", .{ .string = "custom" });
    try obj.put(alloc, "customType", .{ .string = custom_type });
    if (data) |d| try obj.put(alloc, "data", d);
    try putBaseTail(alloc, &obj, id, parent_id, timestamp);
    return .{ .kind = .custom, .obj = obj };
}

/// A `custom_message` entry: an extension's message in the conversation.
pub fn newCustomMessage(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, custom_type: []const u8, content: std.json.Value, display: bool) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try obj.put(alloc, "type", .{ .string = "custom_message" });
    try obj.put(alloc, "customType", .{ .string = custom_type });
    try obj.put(alloc, "content", content);
    try obj.put(alloc, "display", .{ .bool = display });
    try putBaseTail(alloc, &obj, id, parent_id, timestamp);
    return .{ .kind = .custom_message, .obj = obj };
}

/// A `label` entry: a name an extension gave to another entry.
pub fn newLabel(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, target_id: []const u8, label: ?[]const u8) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .label, id, parent_id, timestamp);
    try obj.put(alloc, "targetId", .{ .string = target_id });
    if (label) |l| try obj.put(alloc, "label", .{ .string = l });
    return .{ .kind = .label, .obj = obj };
}

/// A `session_info` entry: the name the user gave the session.
pub fn newSessionInfo(alloc: std.mem.Allocator, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8, name: ?[]const u8) !Entry {
    var obj: std.json.ObjectMap = try newObjectMap(alloc);
    try putBase(alloc, &obj, .session_info, id, parent_id, timestamp);
    if (name) |n| try obj.put(alloc, "name", .{ .string = n });
    return .{ .kind = .session_info, .obj = obj };
}

fn putBaseTail(alloc: std.mem.Allocator, obj: *std.json.ObjectMap, id: []const u8, parent_id: ?[]const u8, timestamp: []const u8) !void {
    try obj.put(alloc, "id", .{ .string = id });
    try obj.put(alloc, "parentId", if (parent_id) |p| .{ .string = p } else .null);
    try obj.put(alloc, "timestamp", .{ .string = timestamp });
}

// ---------------------------------------------------------------------------
// the compaction
// ---------------------------------------------------------------------------

/// The entries a session contributes to the model context.
///
/// The path runs from the root to the leaf. A compaction on the path cuts
/// it: the context is the compaction, the entries it keeps - the ones from
/// `firstKeptEntryId` up to the compaction - and the entries after it.
///
/// Pi 1.4.0 removed the legacy `retainedTail` field: a compaction that still
/// carries one is an ordinary compaction, and the field is ignored.
pub fn buildContextEntries(alloc: std.mem.Allocator, session: *const Session, leaf_id: ?[]const u8) ![]Entry {
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    defer index.deinit(session.owner);
    for (session.entries.items, 0..) |*entry, i| {
        const id = entry.id() orelse continue;
        try index.put(session.owner, id, i);
    }

    // The leaf is the last entry unless the caller names one.
    var leaf: ?usize = null;
    if (leaf_id) |id| {
        leaf = index.get(id) orelse return error.UnknownEntry;
    } else if (session.entries.items.len > 0) {
        leaf = session.entries.items.len - 1;
    }

    // Walk from the leaf to the root.
    var path: std.ArrayListUnmanaged(usize) = .empty;
    defer path.deinit(alloc);
    var current = leaf;
    while (current) |i| {
        if (path.items.len >= session.entries.items.len) return error.CyclicParentGraph;
        try path.append(alloc, i);
        const parent = session.entries.items[i].parentId() orelse break;
        current = index.get(parent) orelse return error.MissingParent;
    }
    std.mem.reverse(usize, path.items);

    // The last compaction on the path wins.
    var compaction: ?usize = null;
    for (path.items, 0..) |i, position| {
        if (session.entries.items[i].kind == .compaction) compaction = position;
    }

    var out: std.ArrayListUnmanaged(Entry) = .empty;
    errdefer out.deinit(alloc);

    const cut = compaction orelse {
        for (path.items) |i| try out.append(alloc, session.entries.items[i]);
        return out.toOwnedSlice(alloc);
    };

    try out.append(alloc, session.entries.items[path.items[cut]]);

    const compaction_entry = &session.entries.items[path.items[cut]];
    {
        const first_kept = compaction_entry.compactionFirstKeptEntryId();
        // Pi 1.4.0 appendCompaction: `firstKeptEntryId ?? id` - a missing id keeps nothing
        // before the compaction (session-manager.js buildContextEntries).
        const kept = first_kept orelse (compaction_entry.id() orelse "");
        var started = false;
        for (path.items[0..cut]) |i| {
            const id = session.entries.items[i].id() orelse continue;
            if (!started) {
                if (!std.mem.eql(u8, id, kept)) continue;
                started = true;
            }
            const e = &session.entries.items[i];
            if (e.kind == .message and std.mem.eql(u8, e.messageRole() orelse "", "system")) continue;
            try out.append(alloc, e.*);
        }
    }
    for (path.items[cut + 1 ..]) |i| try out.append(alloc, session.entries.items[i]);
    return out.toOwnedSlice(alloc);
}

/// Pi 1.4.0 `buildSessionProjection` (session-manager.js): apply the latest `context_edit` per
/// target to the context entries. A null replacement omits the target; a replacement keeps the
/// role and metadata and changes only `content` (string content of an assistant/toolResult
/// becomes one text block). A compaction after index 0 contributes nothing. `arena` owns the
/// edited copies; unedited entries are returned as-is.
pub fn applyContextEdits(arena: std.mem.Allocator, context: []const Entry) ![]Entry {
    return applyContextEditsImpl(arena, context, false);
}

/// Like `applyContextEdits` but index-preserving, as Pi's projection is: an omitted target and a
/// compaction after index 0 stay in the list (unedited). Use `isOmittedByEdit` / the index to
/// tell the caller they contribute no message. The output is 1:1 with `context` minus nothing.
pub fn applyContextEditsKeepOmitted(arena: std.mem.Allocator, context: []const Entry) ![]Entry {
    return applyContextEditsImpl(arena, context, true);
}

/// True when the latest `context_edit` targeting `entry` has a null replacement.
pub fn isOmittedByEdit(context: []const Entry, entry: *const Entry) bool {
    const id = entry.id() orelse return false;
    var omitted = false;
    for (context) |*e| {
        if (e.kind != .context_edit) continue;
        const target = e.stringField("targetId") orelse continue;
        if (!std.mem.eql(u8, target, id)) continue;
        omitted = (e.field("replacement") orelse .null) != .object;
    }
    return omitted;
}

fn applyContextEditsImpl(arena: std.mem.Allocator, context: []const Entry, keep_omitted: bool) ![]Entry {
    var edits: std.StringHashMapUnmanaged(*const Entry) = .empty;
    defer edits.deinit(arena);
    for (context) |*entry| {
        if (entry.kind != .context_edit) continue;
        const target = entry.stringField("targetId") orelse continue;
        try edits.put(arena, target, entry);
    }
    var out: std.ArrayListUnmanaged(Entry) = .empty;
    for (context, 0..) |entry, index| {
        if (entry.kind == .compaction and index > 0) {
            if (keep_omitted) try out.append(arena, entry);
            continue;
        }
        const edit = if (entry.id()) |id| edits.get(id) else null;
        const e = edit orelse {
            try out.append(arena, entry);
            continue;
        };
        const replacement = switch (e.field("replacement") orelse .null) {
            .object => |o| o,
            else => { // null replacement omits the target
                if (keep_omitted) try out.append(arena, entry);
                continue;
            },
        };
        const content = replacement.get("content") orelse .null;
        if (entry.kind == .custom_message) {
            var obj = try entry.obj.clone(arena);
            try obj.put(arena, "content", content);
            try out.append(arena, .{ .kind = entry.kind, .obj = obj, .source_line = entry.source_line });
            continue;
        }
        const message = entry.messageObject() orelse {
            try out.append(arena, entry);
            continue;
        };
        const role = if (message.get("role")) |r| (if (r == .string) r.string else "") else "";
        const editable = std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant") or std.mem.eql(u8, role, "toolResult");
        if (entry.kind != .message or !editable) {
            try out.append(arena, entry);
            continue;
        }
        var new_content = content;
        if (content == .string and (std.mem.eql(u8, role, "assistant") or std.mem.eql(u8, role, "toolResult"))) {
            var block: std.json.ObjectMap = try newObjectMap(arena);
            try block.put(arena, "type", .{ .string = "text" });
            try block.put(arena, "text", content);
            var arr = std.json.Array.init(arena);
            try arr.append(.{ .object = block });
            new_content = .{ .array = arr };
        }
        var message_copy = try message.clone(arena);
        try message_copy.put(arena, "content", new_content);
        var obj = try entry.obj.clone(arena);
        try obj.put(arena, "message", .{ .object = message_copy });
        try out.append(arena, .{ .kind = entry.kind, .obj = obj, .source_line = entry.source_line });
    }
    return out.toOwnedSlice(arena);
}

/// Pi 1.4.0 `sessionEntryToContextMessages` (session-manager.js:170-175): a message with null or
/// missing content gets `""` for role `system` and `[]` for user/assistant/toolResult. Returns
/// null when the content is present (use it as-is) or the role is not one of those.
pub fn nullContentReplacement(entry: *const Entry) ?std.json.Value {
    const message = entry.messageObject() orelse return null;
    const content = message.get("content") orelse std.json.Value.null;
    if (content != .null) return null;
    const role = entry.messageRole() orelse return null;
    if (std.mem.eql(u8, role, "system")) return .{ .string = "" };
    if (std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant") or std.mem.eql(u8, role, "toolResult"))
        return .{ .array = std.json.Array.init(std.heap.page_allocator) };
    return null;
}

// ---------------------------------------------------------------------------
// the names
// ---------------------------------------------------------------------------

/// The directory name pi keeps a working directory's sessions in.
///
/// pi takes the resolved working directory, strips one leading separator
/// and replaces every `/`, `\` and `:` with `-`. `C:\Users\alice` becomes
/// `--C--Users-alice--` and `/home/user/proj` becomes
/// `--home-user-proj--`.
pub fn sessionDirNameAlloc(alloc: std.mem.Allocator, cwd: []const u8) ![]u8 {
    var start: usize = 0;
    if (cwd.len > 0 and (cwd[0] == '/' or cwd[0] == '\\')) start = 1;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "--");
    for (cwd[start..]) |c| {
        try out.append(alloc, switch (c) {
            '/', '\\', ':' => '-',
            else => c,
        });
    }
    try out.appendSlice(alloc, "--");
    return out.toOwnedSlice(alloc);
}

/// The file name pi gives a session: the creation timestamp with `:` and
/// `.` replaced by `-`, then the session id, then `.jsonl`.
pub fn sessionFileNameAlloc(alloc: std.mem.Allocator, timestamp_iso: []const u8, session_id: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    for (timestamp_iso) |c| {
        try out.append(alloc, switch (c) {
            ':', '.' => '-',
            else => c,
        });
    }
    try out.append(alloc, '_');
    try out.appendSlice(alloc, session_id);
    try out.appendSlice(alloc, ".jsonl");
    return out.toOwnedSlice(alloc);
}

/// The ISO-8601 UTC timestamp pi writes: `2026-10-18T23:29:45.463Z`.
pub fn isoFromUnixMs(ms: i64) [24]u8 {
    const day_ms: i64 = 86_400_000;
    var days = @divTrunc(ms, day_ms);
    var rem = @rem(ms, day_ms);
    if (rem < 0) {
        rem += day_ms;
        days -= 1;
    }
    const civil = civilFromDays(days);
    // Zig 0.17 prints a sign in front of a positive signed integer, so the
    // year is written as an unsigned one: pi's timestamps have four digits.
    const year: u32 = @intCast(@max(civil.year, 0));
    const millis: u16 = @intCast(@rem(rem, 1000));
    const seconds: u16 = @intCast(@rem(@divTrunc(rem, 1000), 60));
    const minutes: u16 = @intCast(@rem(@divTrunc(rem, 60_000), 60));
    const hours: u16 = @intCast(@divTrunc(rem, 3_600_000));
    var buf: [32]u8 = undefined;
    const written = std.fmt.bufPrint(
        &buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z",
        .{ year, civil.month, civil.day, hours, minutes, seconds, millis },
    ) catch unreachable;
    std.debug.assert(written.len == 24);
    var out: [24]u8 = undefined;
    @memcpy(out[0..], buf[0..24]);
    return out;
}

const CivilDate = struct { year: i64, month: u32, day: u32 };

fn isoField(raw: []const u8) ?u16 {
    var value: u16 = 0;
    for (raw) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// The Unix time an ISO-8601 UTC timestamp names, or null when the
/// timestamp is not one pz wrote.
pub fn isoToUnixMs(iso: []const u8) ?i64 {
    if (iso.len < 19) return null;
    const year = isoField(iso[0..4]) orelse return null;
    if (iso[4] != '-') return null;
    const month = isoField(iso[5..7]) orelse return null;
    if (iso[7] != '-') return null;
    const day = isoField(iso[8..10]) orelse return null;
    if (iso[10] != 'T' and iso[10] != ' ') return null;
    const hour = isoField(iso[11..13]) orelse return null;
    if (iso[13] != ':') return null;
    const minute = isoField(iso[14..16]) orelse return null;
    if (iso[16] != ':') return null;
    const second = isoField(iso[17..19]) orelse return null;

    // Reject impossible dates before converting them to a day count. A
    // normalized value of zero would otherwise look like an explicit epoch.
    if (month < 1 or month > 12 or day < 1) return null;
    if (day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;

    var millis: i64 = 0;
    var rest = iso[19..];
    if (rest.len > 0 and rest[0] == '.') {
        var i: usize = 1;
        var digits: usize = 0;
        var value: i64 = 0;
        while (i < rest.len and rest[i] >= '0' and rest[i] <= '9') : (i += 1) {
            if (digits < 3) value = value * 10 + (rest[i] - '0');
            digits += 1;
        }
        if (digits == 0) return null;
        while (digits < 3) : (digits += 1) value *= 10;
        millis = value;
        rest = rest[i..];
    }
    if (rest.len > 0 and rest[0] == 'Z') rest = rest[1..];
    if (rest.len != 0) return null;

    const days = daysFromCivil(year, month, day);
    const seconds = (@as(i64, hour) * 60 + minute) * 60 + second;
    return days * 86_400_000 + seconds * 1000 + millis;
}

/// The number of days since the Unix epoch of a proleptic Gregorian date.
fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = year_in - (if (month <= 2) @as(i64, 1) else @as(i64, 0));
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const doy = @divFloor(153 * (month + (if (month > 2) @as(i64, -3) else @as(i64, 9))) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

/// The proleptic Gregorian date of a day count since the Unix epoch.
fn civilFromDays(z_in: i64) CivilDate {
    const z = z_in + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = mp + (if (mp < 10) @as(i64, 3) else @as(i64, -9));
    const y = yoe + era * 400 + (if (m <= 2) @as(i64, 1) else @as(i64, 0));
    return .{ .year = y, .month = @intCast(m), .day = @intCast(d) };
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| integralFloat(f),
        // Interpret only the typed read as Pi's JSON.parse number. The retained
        // document lexeme is never replaced by its binary64 interpretation.
        .number_string => |s| integralFloat(std.fmt.parseFloat(f64, s) catch return null),
        else => null,
    };
}

fn integralFloat(value: f64) ?i64 {
    // maxInt(i64) rounds UP to 2^63 in f64: use an exclusive upper bound.
    if (!std.math.isFinite(value) or value < -0x1p63 or value >= 0x1p63 or @trunc(value) != value) return null;
    return @intFromFloat(value);
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

/// A pi session file, written by hand from pi's documented format.
///
/// It is a synthetic file: no line of it came from a real session.
const fixture = @embedFile("fixtures/pi_session_v3.jsonl");

/// The fixture without the carriage returns a CRLF checkout leaves in it.
fn normalizedFixture(alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    for (fixture) |c| {
        if (c == '\r') continue;
        try out.append(alloc, c);
    }
    return out.toOwnedSlice(alloc);
}

fn userMessageObject(alloc: std.mem.Allocator, text: []const u8) !std.json.ObjectMap {
    var block: std.json.ObjectMap = try newObjectMap(alloc);
    try block.put(alloc, "type", .{ .string = "text" });
    try block.put(alloc, "text", .{ .string = text });
    var content: std.json.Array = .init(alloc);
    try content.append(.{ .object = block });

    var message: std.json.ObjectMap = try newObjectMap(alloc);
    try message.put(alloc, "role", .{ .string = "user" });
    try message.put(alloc, "content", .{ .array = content });
    return message;
}

test "pi session directory name replaces the separators" {
    const alloc = std.testing.allocator;

    const windows = try sessionDirNameAlloc(alloc, "C:\\Users\\alice\\project");
    defer alloc.free(windows);
    try std.testing.expectEqualStrings("--C--Users-alice-project--", windows);

    const posix = try sessionDirNameAlloc(alloc, "/home/user/project");
    defer alloc.free(posix);
    try std.testing.expectEqualStrings("--home-user-project--", posix);

    // pi strips exactly one leading separator, and the root is then empty.
    const root = try sessionDirNameAlloc(alloc, "/");
    defer alloc.free(root);
    try std.testing.expectEqualStrings("----", root);
}

test "pi session file name replaces the colons and the dot" {
    const alloc = std.testing.allocator;
    const name = try sessionFileNameAlloc(alloc, "2026-08-16T00:04:12.696Z", "01a007e2");
    defer alloc.free(name);
    try std.testing.expectEqualStrings("2026-08-16T00-04-12-696Z_01a007e2.jsonl", name);
}

test "the pi timestamp is UTC with milliseconds" {
    const ms = isoToUnixMs("2026-08-16T00:04:12.696Z") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("2026-08-16T00:04:12.696Z", &isoFromUnixMs(ms));
    try std.testing.expect(isoToUnixMs("2026-08-16T00:04:12Z") != null);
    try std.testing.expect(isoToUnixMs("not a timestamp") == null);
    try std.testing.expectEqual(@as(?i64, 0), isoToUnixMs("1970-01-01T00:00:00.000Z"));
    try std.testing.expectEqual(@as(?i64, -1), isoToUnixMs("1969-12-31T23:59:59.9999Z"));
    try std.testing.expectEqual(@as(?i64, 100), isoToUnixMs("1970-01-01 00:00:00.1"));
    try std.testing.expect(isoToUnixMs("2000-02-29T23:59:59Z") != null);
    for ([_][]const u8{
        "1970-01-01T00:00:00.Z", "1970-01-00T24:00:00Z", "1970-01-01T+0:00:00Z",
        "1970-01-01T00:60:00Z",  "1970-01-01T00:00:60Z", "1970-01-01T24:00:00Z",
        "1900-02-29T00:00:00Z",  "2026-04-31T00:00:00Z", "9999-13-01T00:00:00Z",
    }) |invalid| try std.testing.expect(isoToUnixMs(invalid) == null);
}

test "a pi session file opens and yields the nine entry types" {
    const alloc = std.testing.allocator;
    const bytes = try normalizedFixture(alloc);
    defer alloc.free(bytes);

    var session = try parseSession(alloc, bytes);
    defer session.deinit();

    try std.testing.expectEqual(@as(u32, 3), session.header.version);
    try std.testing.expectEqual(@as(u32, 3), session.source_version);
    try std.testing.expect(!session.migrated);
    try std.testing.expectEqualStrings("01a007e2-0000-4000-8000-000000000001", session.header.id);
    try std.testing.expectEqualStrings("C:\\Users\\alice\\project", session.header.cwd);
    try std.testing.expect(session.header.parent_session == null);

    try std.testing.expectEqual(@as(usize, 12), session.entries.items.len);

    // Every type pi writes is recognised, and every one of them is there.
    var seen: u16 = 0;
    for (session.entries.items) |*entry| {
        try std.testing.expect(entry.kind != .unknown);
        for (all_kinds, 0..) |kind, i| {
            if (entry.kind == kind) seen |= @as(u16, 1) << @intCast(i);
        }
    }
    // This fixture holds the nine 0.85.1 kinds; the two 1.4.0 kinds (`usage`,
    // `context_edit`) are covered by "usage and context_edit entries parse,
    // survive a rewrite and project per pi 1.4.0".
    const fixture_kinds = all_kinds.len - 2;
    try std.testing.expectEqual(@as(u16, (@as(u16, 1) << @intCast(fixture_kinds)) - 1), seen);

    // The entries carry the fields the format gives them.
    const user = session.entries.items[2];
    try std.testing.expectEqualStrings("e0000003", user.id().?);
    try std.testing.expectEqualStrings("e0000002", user.parentId().?);
    try std.testing.expectEqualStrings("user", user.messageRole().?);

    const assistant = session.entries.items[3];
    try std.testing.expectEqualStrings("assistant", assistant.messageRole().?);
    const content = assistant.messageContent().?;
    try std.testing.expectEqual(@as(usize, 1), content.items.len);

    const tool = session.entries.items[4];
    try std.testing.expectEqualStrings("toolCall", tool.messageContent().?.items[0].object.get("type").?.string);

    const compaction = session.entries.items[6];
    try std.testing.expectEqual(Kind.compaction, compaction.kind);
    try std.testing.expectEqualStrings("the user said hello", compaction.compactionSummary().?);
    try std.testing.expectEqualStrings("e0000003", compaction.compactionFirstKeptEntryId().?);
    try std.testing.expectEqual(@as(i64, 1200), compaction.compactionTokensBefore().?);

    try std.testing.expectEqualStrings("a branch off the greeting", session.entries.items[7].branchSummaryText().?);
    try std.testing.expectEqualStrings("pz-fixture", session.entries.items[8].customType().?);
    try std.testing.expectEqualStrings("first reply", session.entries.items[10].labelText().?);
    try std.testing.expectEqualStrings("greeting", session.entries.items[11].sessionName().?);
}

test "a pi session round-trips byte for byte" {
    const alloc = std.testing.allocator;
    const bytes = try normalizedFixture(alloc);
    defer alloc.free(bytes);

    var session = try parseSession(alloc, bytes);
    defer session.deinit();

    const written = try writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(bytes, written);
}

test "canonical serializer reports allocation failures as OutOfMemory" {
    const alloc = std.testing.allocator;
    const raw = try normalizedFixture(alloc);
    defer alloc.free(raw);
    var session = try parseSession(alloc, raw);
    defer session.deinit();
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(failing: std.mem.Allocator, value: *const Session) !void {
            const bytes = try writeSessionAlloc(failing, value);
            defer failing.free(bytes);
        }
    }.check, .{&session});
}

test "a malformed line is rejected without repairing history" {
    const alloc = std.testing.allocator;
    const raw =
        "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-08-16T00:04:12.696Z\",\"cwd\":\"/tmp/x\"}\n" ++
        "this is not json\n" ++
        "\n" ++
        "[1,2,3]\n" ++
        "{\"type\":\"message\",\"id\":\"e1\",\"parentId\":null,\"timestamp\":\"2026-08-16T00:04:13.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n";

    try std.testing.expectError(error.MalformedSessionLine, parseSession(alloc, raw));
}

test "a file without a session header is refused" {
    const alloc = std.testing.allocator;
    const raw = "{\"type\":\"message\",\"id\":\"e1\",\"parentId\":null,\"timestamp\":\"x\",\"message\":{}}\n";
    try std.testing.expectError(error.NotPiSession, parseSession(alloc, raw));
}

test "an empty file is refused" {
    try std.testing.expectError(error.EmptySessionFile, parseSession(std.testing.allocator, ""));
}

test "a v1 session migrates to v3" {
    const alloc = std.testing.allocator;
    // A v1 file has no version, no id and no parent chain, and a compaction
    // names the entry it keeps by its position.
    const raw =
        "{\"type\":\"session\",\"id\":\"s1\",\"timestamp\":\"2026-08-16T00:04:12.696Z\",\"cwd\":\"/tmp/x\"}\n" ++
        "{\"type\":\"message\",\"timestamp\":\"2026-08-16T00:04:13.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n" ++
        "{\"type\":\"compaction\",\"timestamp\":\"2026-08-16T00:05:00.000Z\",\"summary\":\"s\",\"firstKeptEntryIndex\":1}\n";

    var session = try parseSession(alloc, raw);
    defer session.deinit();

    try std.testing.expectEqual(@as(u32, 1), session.source_version);
    try std.testing.expect(session.migrated);
    try std.testing.expectEqual(@as(u32, 3), session.header.version);
    try std.testing.expectEqual(@as(usize, 2), session.entries.items.len);

    // Every entry got an id, and the chain is linear.
    const first = session.entries.items[0].id().?;
    try std.testing.expectEqual(@as(usize, 8), first.len);
    try std.testing.expect(session.entries.items[0].parentId() == null);
    try std.testing.expectEqualStrings(first, session.entries.items[1].parentId().?);
    try std.testing.expect(session.entries.items[1].id() != null);

    // The compaction names the entry it keeps by id now.
    const compaction = session.entries.items[1];
    try std.testing.expectEqualStrings(first, compaction.compactionFirstKeptEntryId().?);
    try std.testing.expect(compaction.intField("firstKeptEntryIndex") == null);
}

test "a v2 session migrates to v3" {
    const alloc = std.testing.allocator;
    // v2 renamed the hook role in v3.
    const raw =
        "{\"type\":\"session\",\"version\":2,\"id\":\"s1\",\"timestamp\":\"2026-08-16T00:04:12.696Z\",\"cwd\":\"/tmp/x\"}\n" ++
        "{\"type\":\"message\",\"id\":\"e1\",\"parentId\":null,\"timestamp\":\"2026-08-16T00:04:13.000Z\",\"message\":{\"role\":\"hookMessage\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n";

    var session = try parseSession(alloc, raw);
    defer session.deinit();

    try std.testing.expectEqual(@as(u32, 2), session.source_version);
    try std.testing.expect(session.migrated);
    try std.testing.expectEqual(@as(u32, 3), session.header.version);
    try std.testing.expectEqualStrings("custom", session.entries.items[0].messageRole().?);
}

test "a session that is already v3 is left alone" {
    const alloc = std.testing.allocator;
    const bytes = try normalizedFixture(alloc);
    defer alloc.free(bytes);

    var session = try parseSession(alloc, bytes);
    defer session.deinit();
    try std.testing.expect(!session.migrated);
    try std.testing.expectEqual(@as(u32, 3), session.source_version);
}

test "the compaction drops the entries it replaced" {
    const alloc = std.testing.allocator;
    const bytes = try normalizedFixture(alloc);
    defer alloc.free(bytes);

    var session = try parseSession(alloc, bytes);
    defer session.deinit();

    const context = try buildContextEntries(alloc, &session, null);
    defer alloc.free(context);

    // The compaction comes first, then the entries it keeps, then the
    // entries after it. The model_change and the thinking_level_change
    // that came before the first kept entry are gone.
    const ids = [_][]const u8{
        "e0000007",
        "e0000003",
        "e0000004",
        "e0000005",
        "e0000006",
        "e0000008",
        "e0000009",
        "e000000a",
        "e000000b",
        "e000000c",
    };
    try std.testing.expectEqual(ids.len, context.len);
    for (context, ids) |entry, id| {
        try std.testing.expectEqualStrings(id, entry.id().?);
    }
}

test "PI140-P43-no-retained-tail" {
    const alloc = std.testing.allocator;
    const raw =
        "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-08-16T00:04:12.696Z\",\"cwd\":\"/tmp/x\"}\n" ++
        "{\"type\":\"message\",\"id\":\"e1\",\"parentId\":null,\"timestamp\":\"2026-08-16T00:04:13.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"old\"}]}}\n" ++
        "{\"type\":\"message\",\"id\":\"e2\",\"parentId\":\"e1\",\"timestamp\":\"2026-08-16T00:04:14.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"kept\"}]}}\n" ++
        "{\"type\":\"compaction\",\"id\":\"e3\",\"parentId\":\"e2\",\"timestamp\":\"2026-08-16T00:05:00.000Z\",\"summary\":\"s\",\"firstKeptEntryId\":\"e2\",\"retainedTail\":[{\"type\":\"text\",\"text\":\"legacy\"}]}\n" ++
        "{\"type\":\"message\",\"id\":\"e4\",\"parentId\":\"e3\",\"timestamp\":\"2026-08-16T00:06:00.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"new\"}]}}\n";

    var session = try parseSession(alloc, raw);
    defer session.deinit();

    const context = try buildContextEntries(alloc, &session, null);
    defer alloc.free(context);

    // The legacy field is ignored, not honoured: the compaction is an ordinary
    // one, so the entry it keeps stays in the context.
    try std.testing.expectEqual(@as(usize, 3), context.len);
    try std.testing.expectEqualStrings("e3", context[0].id().?);
    try std.testing.expectEqualStrings("e2", context[1].id().?);
    try std.testing.expectEqualStrings("e4", context[2].id().?);
    // The field is still carried verbatim: a read/rewrite cycle keeps it.
    const written = try writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"retainedTail\"") != null);

    // The session format is documented.
    const doc = try readSessionFormatDoc(alloc);
    defer alloc.free(doc);
    for ([_][]const u8{
        "firstKeptEntryId",
        "systemMessage",
        "\"usage\"",
        "\"context_edit\"",
        "buildSessionProjection()",
    }) |needle| {
        if (std.mem.indexOf(u8, doc, needle) == null) {
            std.debug.print("docs/session-format.md does not document {s}\n", .{needle});
            return error.TestExpectedEqual;
        }
    }
}

/// The session format document (`docs/session-format.md`).
///
/// The test binary runs from the project root; the search walks up a few
/// levels so that a run from a subdirectory finds it too.
fn readSessionFormatDoc(alloc: std.mem.Allocator) ![]u8 {
    var dir_buf: [4096]u8 = undefined;
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    if (cwd.len >= dir_buf.len) return error.FileNotFound;
    @memcpy(dir_buf[0..cwd.len], cwd);
    var len = cwd.len;
    var level: usize = 0;
    while (level < 6) : (level += 1) {
        var path_buf: [4352]u8 = undefined;
        const candidate = std.fmt.bufPrint(&path_buf, "{s}/docs/session-format.md", .{dir_buf[0..len]}) catch return error.FileNotFound;
        const file = iog.openFileAbsolute(candidate, .{}) catch {
            const parent = std.fs.path.dirname(dir_buf[0..len]) orelse break;
            if (parent.len == 0 or parent.len >= len) break;
            len = parent.len;
            @memcpy(dir_buf[0..len], parent);
            continue;
        };
        defer file.close(iog.get());
        return iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
    }
    return error.FileNotFound;
}

test "a user message alone leaves a file (pi 1.4.0 _hasConversation)" {
    const alloc = std.testing.allocator;
    var session = try initSession(alloc, .{ .id = "s1", .timestamp = "2026-08-16T00:04:12.696Z", .cwd = "/tmp/x", .parent_session = null, .version = current_version });
    defer session.deinit();
    const arena = session.allocator();
    try appendEntry(&session, try newMessage(arena, "e1", null, "2026-08-16T00:04:13.000Z", try userMessageObject(arena, "hi")));
    try std.testing.expect(hasAssistant(&session));
}

test "usage and context_edit entries parse, survive a rewrite and project per pi 1.4.0" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-08-16T00:04:12.696Z","cwd":"/tmp/x"}
        \\{"type":"message","id":"a1","parentId":null,"timestamp":"2026-08-16T00:04:13.000Z","message":{"role":"user","content":"old","timestamp":1}}
        \\{"type":"message","id":"a2","parentId":"a1","timestamp":"2026-08-16T00:04:14.000Z","message":{"role":"assistant","content":[{"type":"text","text":"reply"}],"api":"x","provider":"p","model":"m","stopReason":"stop","timestamp":2}}
        \\{"type":"usage","id":"u1","parentId":"a2","timestamp":"2026-08-16T00:04:15.000Z","kind":"compaction","provider":"p","model":"m","usage":{"input":1,"output":2},"note":"n"}
        \\{"type":"context_edit","id":"c1","parentId":"u1","timestamp":"2026-08-16T00:04:16.000Z","targetId":"a2","replacement":{"content":"first"}}
        \\{"type":"context_edit","id":"c2","parentId":"c1","timestamp":"2026-08-16T00:04:17.000Z","targetId":"a2","replacement":{"content":"edited"}}
        \\{"type":"context_edit","id":"c3","parentId":"c2","timestamp":"2026-08-16T00:04:18.000Z","targetId":"a1","replacement":null}
        \\
    ;
    var session = try parseSession(alloc, raw);
    defer session.deinit();
    try std.testing.expectEqual(Kind.usage, session.entries.items[2].kind);
    try std.testing.expectEqual(Kind.context_edit, session.entries.items[3].kind);
    const written = try writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(raw, written);

    const context = try buildContextEntries(alloc, &session, null);
    defer alloc.free(context);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const projected = try applyContextEdits(arena.allocator(), context);
    // a1 omitted (null replacement); a2 keeps role/metadata, content is one text block.
    var messages: usize = 0;
    for (projected) |*entry| {
        if (entry.kind != .message) continue;
        messages += 1;
        try std.testing.expectEqualStrings("assistant", entry.messageRole().?);
        const message = entry.messageObject().?;
        try std.testing.expectEqualStrings("edited", entry.messageContent().?.items[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("p", message.get("provider").?.string);
        try std.testing.expectEqualStrings("2", message.get("timestamp").?.number_string);
    }
    try std.testing.expectEqual(@as(usize, 1), messages);
}

test "compaction without firstKeptEntryId keeps nothing; system messages are dropped from the kept range" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-08-16T00:04:12.696Z","cwd":"/tmp/x"}
        \\{"type":"message","id":"a1","parentId":null,"timestamp":"2026-08-16T00:04:13.000Z","message":{"role":"user","content":"old","timestamp":1}}
        \\{"type":"compaction","id":"k1","parentId":"a1","timestamp":"2026-08-16T00:04:14.000Z","summary":"s","tokensBefore":5,"systemMessage":{"role":"system","sections":[],"toolsAdded":[],"toolsRemoved":[],"content":null,"timestamp":1787011454000}}
        \\{"type":"message","id":"a3","parentId":"k1","timestamp":"2026-08-16T00:04:15.000Z","message":{"role":"user","content":"new","timestamp":3}}
        \\{"type":"message","id":"a4","parentId":"a3","timestamp":"2026-08-16T00:04:16.000Z","message":{"role":"system","sections":[],"toolsAdded":[],"toolsRemoved":[],"content":null,"timestamp":4}}
        \\{"type":"compaction","id":"k2","parentId":"a4","timestamp":"2026-08-16T00:04:17.000Z","summary":"t","firstKeptEntryId":"a3","tokensBefore":6}
        \\
    ;
    var session = try parseSession(alloc, raw);
    defer session.deinit();
    const first = try buildContextEntries(alloc, &session, "k1");
    defer alloc.free(first);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqualStrings("k1", first[0].id().?);
    try std.testing.expect(first[0].field("systemMessage") != null);
    const second = try buildContextEntries(alloc, &session, null);
    defer alloc.free(second);
    // k2, a3 (a4 system dropped)
    try std.testing.expectEqual(@as(usize, 2), second.len);
    try std.testing.expectEqualStrings("a3", second[1].id().?);
}

test "compaction systemMessage survives read and write byte-identically (pi 1.4.0 session-manager.js:885-896)" {
    const alloc = std.testing.allocator;
    // timestamp of the systemMessage is new Date(entry.timestamp).getTime() = 1786838654000.
    const raw =
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-08-16T00:04:12.696Z","cwd":"/tmp/x"}
        \\{"type":"message","id":"a1","parentId":null,"timestamp":"2026-08-16T00:04:13.000Z","message":{"role":"user","content":"old","timestamp":1}}
        \\{"type":"compaction","id":"k1","parentId":"a1","timestamp":"2026-08-16T00:04:14.000Z","summary":"s","firstKeptEntryId":"k1","tokensBefore":5,"systemMessage":{"role":"system","sections":[{"title":"t"}],"toolsAdded":["bash"],"toolsRemoved":[],"content":null,"timestamp":1786838654000}}
        \\
    ;
    var session = try parseSession(alloc, raw);
    defer session.deinit();
    const written = try writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(raw, written);
    const sys = session.entries.items[1].field("systemMessage").?.object;
    try std.testing.expectEqual(@as(i64, 1786838654000), isoToUnixMs("2026-08-16T00:04:14.000Z").?);
    try std.testing.expectEqualStrings("1786838654000", sys.get("timestamp").?.number_string);
}

test "role system message with null content reads as empty string and is not user/assistant (pi 1.4.0 session-manager.js:170-171)" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-08-16T00:04:12.696Z","cwd":"/tmp/x"}
        \\{"type":"message","id":"a1","parentId":null,"timestamp":"2026-08-16T00:04:13.000Z","message":{"role":"system","sections":[],"toolsAdded":[],"toolsRemoved":[],"content":null,"timestamp":1}}
        \\{"type":"message","id":"a2","parentId":"a1","timestamp":"2026-08-16T00:04:14.000Z","message":{"role":"user","content":null,"timestamp":2}}
        \\
    ;
    var session = try parseSession(alloc, raw);
    defer session.deinit();
    const sys = nullContentReplacement(&session.entries.items[0]).?;
    try std.testing.expectEqualStrings("", sys.string);
    const user = nullContentReplacement(&session.entries.items[1]).?;
    try std.testing.expectEqual(@as(usize, 0), user.array.items.len);
    const written = try writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(raw, written);
}

test "newCompactionWithSystem writes pi 1.4.0 systemMessage timestamp and own-id fallback" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var sys: std.json.ObjectMap = try newObjectMap(a);
    try sys.put(a, "role", .{ .string = "system" });
    const entry = try newCompactionWithSystem(a, "k1", "p1", "2026-08-16T00:04:14.000Z", "s", null, 5, sys);
    try std.testing.expectEqualStrings("k1", entry.compactionFirstKeptEntryId().?);
    const message = entry.field("systemMessage").?.object;
    try std.testing.expectEqual(isoToUnixMs("2026-08-16T00:04:14.000Z").?, message.get("timestamp").?.integer);
    const usage = try newUsage(a, "u1", "k1", "2026-08-16T00:04:14.000Z", "compaction", "p", "m", .{ .integer = 1 }, null);
    try std.testing.expect(usage.field("note") == null);
    const edit = try newContextEdit(a, "c1", "u1", "2026-08-16T00:04:14.000Z", "k1", null);
    try std.testing.expect(edit.field("replacement").? == .null);
}

test "no assistant message leaves no file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    var session = try initSession(alloc, .{
        .id = "s1",
        .timestamp = "2026-08-16T00:04:12.696Z",
        .cwd = "/tmp/x",
        .parent_session = null,
        .version = current_version,
    });
    defer session.deinit();

    const arena = session.allocator();
    try appendEntry(&session, try newSessionInfo(arena, "e1", null, "2026-08-16T00:04:13.000Z", "n"));

    try std.testing.expect(!hasAssistant(&session));
    const bytes = try writeSessionAlloc(alloc, &session);
    defer alloc.free(bytes);
    const written = try writeSessionFileWithheld(dir, "s.jsonl", bytes, &session);
    try std.testing.expect(!written);
    try std.testing.expectError(error.FileNotFound, dir.access(iog.get(), "s.jsonl", .{}));
}

test "an assistant message leaves a file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    var session = try initSession(alloc, .{
        .id = "s1",
        .timestamp = "2026-08-16T00:04:12.696Z",
        .cwd = "/tmp/x",
        .parent_session = null,
        .version = current_version,
    });
    defer session.deinit();

    const arena = session.allocator();
    const message = try userMessageObject(arena, "hi");
    try appendEntry(&session, try newMessage(arena, "e1", null, "2026-08-16T00:04:13.000Z", message));
    var assistant: std.json.ObjectMap = try newObjectMap(arena);
    try assistant.put(arena, "role", .{ .string = "assistant" });
    try assistant.put(arena, "content", .{ .array = .init(arena) });
    try appendEntry(&session, try newMessage(arena, "e2", "e1", "2026-08-16T00:04:14.000Z", assistant));

    try std.testing.expect(hasAssistant(&session));
    const bytes = try writeSessionAlloc(alloc, &session);
    defer alloc.free(bytes);
    const written = try writeSessionFileWithheld(dir, "s.jsonl", bytes, &session);
    try std.testing.expect(written);

    // And the file pi would read is the file pz wrote.
    var reread = try readSessionFile(alloc, dir, "s.jsonl");
    defer reread.deinit();
    try std.testing.expectEqual(@as(usize, 2), reread.entries.items.len);
}

test "an entry type pz does not model survives a rewrite" {
    const alloc = std.testing.allocator;
    const raw =
        "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-08-16T00:04:12.696Z\",\"cwd\":\"/tmp/x\"}\n" ++
        "{\"type\":\"future_entry\",\"id\":\"e1\",\"parentId\":null,\"timestamp\":\"2026-08-16T00:04:13.000Z\",\"payload\":{\"x\":1}}\n";

    var session = try parseSession(alloc, raw);
    defer session.deinit();
    try std.testing.expectEqual(Kind.unknown, session.entries.items[0].kind);

    const written = try writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"future_entry\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"payload\":{\"x\":1}") != null);
}

test "a pi session file is read from a directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    const bytes = try normalizedFixture(alloc);
    defer alloc.free(bytes);
    try writeSessionFile(dir, "s.jsonl", bytes);

    var session = try readSessionFile(alloc, dir, "s.jsonl");
    defer session.deinit();
    try std.testing.expectEqual(@as(usize, 12), session.entries.items.len);
    try std.testing.expectError(error.FileNotFound, readSessionFile(alloc, dir, "missing.jsonl"));
}

test "canonical parser rejects unsupported future versions" {
    try std.testing.expectError(error.UnsupportedVersion, parseSession(std.testing.allocator, "{\"type\":\"session\",\"version\":4,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n"));
}

test "canonical parser rejects duplicate and broken parent graphs" {
    const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n";
    const a = "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":null}\n";
    try std.testing.expectError(error.DuplicateEntryId, parseSession(std.testing.allocator, header ++ a ++ a));
    try std.testing.expectError(error.MissingParent, parseSession(std.testing.allocator, header ++
        "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":\"missing\"}\n"));
    try std.testing.expectError(error.CyclicParentGraph, parseSession(std.testing.allocator, header ++
        "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":\"b\"}\n" ++
        "{\"type\":\"custom\",\"id\":\"b\",\"parentId\":\"a\"}\n"));
}

test "canonical parser preserves unknown header fields" {
    const raw = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\",\"plugin\":{\"value\":42}}\n";
    var doc = try parseSession(std.testing.allocator, raw);
    defer doc.deinit();
    const written = try writeSessionAlloc(std.testing.allocator, &doc);
    defer std.testing.allocator.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"plugin\":{\"value\":42}") != null);
}
