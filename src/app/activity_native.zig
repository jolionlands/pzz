//! Existing native installation snapshot. No discovery, provisioning or queue permit.
//! A successful check observes exclusions only for that call; foreign paths may
//! change immediately afterwards. Use and deinit are serialized by the caller.
const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;
const startup = @import("activity_startup.zig");
const guard = @import("../core/tools/path_guard_win.zig");
const private = @import("../core/hub/activity_private_win.zig");
const Allocator = std.mem.Allocator;
const native_io = @import("iog");

const Binding = struct {
    allocator: Allocator,
    selection: OwnedSelection,
    user: private.CurrentUser,
    config: guard.ExistingPath,
    spool: ?guard.ExistingPath,
    snapshot: Snapshot,

    fn deinit(self: *Binding) void {
        if (self.spool) |*spool| spool.deinit();
        self.config.deinit();
        self.user.deinit();
        self.selection.deinit();
        self.* = undefined;
    }
};

pub const Loaded = struct {
    prepared: startup.Loaded,
    binding: ?Binding,

    pub fn recheck(self: *const Loaded) anyerror!void {
        const binding = if (self.binding) |*value| value else return;
        // Foreign identity is freshly observed each time. No foreign ID/handle
        // from an earlier call can authorize this call or any later queue use.
        var checks = try Checkset.open(binding.allocator, binding.selection.value, null);
        defer checks.deinit();
        try checks.recheck();
        try binding.config.recheck();
        if (binding.spool) |*spool| try spool.recheck();
        try checks.checkConfig(&binding.config);
        try checks.checkSpool(&binding.config, if (binding.spool) |*spool| spool else null);
        try qualify(&binding.config, .file, &binding.user, null);
        if (binding.spool) |*spool| try qualify(spool, .directory, &binding.user, null);
        if (!binding.snapshot.eql(try Snapshot.query(binding.config.handle(), null))) return error.ConcurrentModification;
    }
    pub fn deinit(self: *Loaded) void {
        if (self.binding) |*binding| binding.deinit();
        self.prepared.deinit();
        self.* = undefined;
    }
};

pub fn load(allocator: Allocator, selection: startup.Selection) anyerror!Loaded {
    return loadObserved(allocator, selection, null);
}

// Instance-local observation/failure boundary. It can refuse an operation or
// mutate a real owned fixture; it cannot supply identity or privacy evidence.
const Phase = enum { token, open_config, open_exclusion, query, inspect_config, read, after_read, open_spool, inspect_spool, before_publish };
const Observation = struct {
    context: *anyopaque,
    visit: *const fn (*anyopaque, Phase) anyerror!void,
};

fn loadObserved(allocator: Allocator, selection: startup.Selection, observation: ?Observation) anyerror!Loaded {
    try startup.validateSelection(allocator, selection);
    if (selection.path == null) return .{
        .prepared = try startup.prepare(allocator, .{ .excluded_configs = selection.excluded_configs, .excluded_spools = selection.excluded_spools }),
        .binding = null,
    };
    var owned = try OwnedSelection.init(allocator, selection);
    errdefer owned.deinit();
    try observe(observation, .token);
    var user = try private.CurrentUser.init(allocator);
    errdefer user.deinit();
    try observe(observation, .open_config);
    var config = try guard.ExistingPath.open(allocator, owned.value.path.?, .read_file);
    errdefer config.deinit();
    var checks = try Checkset.open(allocator, owned.value, observation);
    defer checks.deinit();
    // All exclusions resolve and the config is disjoint before its first read.
    try checks.checkConfig(&config);
    try qualify(&config, .file, &user, observation);
    const before = try Snapshot.query(config.handle(), observation);
    if (before.size > startup.document_limit) return error.DocumentTooLarge;
    const bytes = readDocument(allocator, config.handle(), observation) catch |err| switch (err) {
        // The same handle's recorded size was within the bound. An observed
        // extra byte now means growth during this transaction, never a retry.
        error.DocumentTooLarge => return error.ConcurrentModification,
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    }
    try observe(observation, .after_read);
    try qualify(&config, .file, &user, observation);
    if (!before.eql(try Snapshot.query(config.handle(), observation)) or bytes.len != before.size) return error.ConcurrentModification;
    var prepared = try startup.prepare(allocator, .{ .path = owned.value.path, .bytes = bytes, .excluded_configs = owned.value.excluded_configs, .excluded_spools = owned.value.excluded_spools });
    errdefer prepared.deinit();
    var spool: ?guard.ExistingPath = null;
    errdefer if (spool) |*value| value.deinit();
    if (prepared.config.spool_dir.len != 0) {
        try observe(observation, .open_spool);
        spool = try guard.ExistingPath.open(allocator, prepared.config.spool_dir, .directory);
        try qualify(&spool.?, .directory, &user, observation);
    }
    try checks.checkSpool(&config, if (spool) |*value| value else null);
    try observe(observation, .before_publish);
    try checks.recheck();
    try config.recheck();
    if (spool) |*value| try value.recheck();
    try checks.checkConfig(&config);
    try checks.checkSpool(&config, if (spool) |*value| value else null);
    // Reinspect privacy before metadata comparison: changed unsafe ACLs refuse
    // as policy failures; other observed file changes are ConcurrentModification.
    try qualify(&config, .file, &user, observation);
    if (spool) |*value| try qualify(value, .directory, &user, observation);
    if (!before.eql(try Snapshot.query(config.handle(), observation))) return error.ConcurrentModification;
    // No fallible work after moving owners into the result. The deferred Checkset
    // closes every foreign handle before the caller can observe this Loaded.
    return .{ .prepared = prepared, .binding = .{ .allocator = allocator, .selection = owned, .user = user, .config = config, .spool = spool, .snapshot = before } };
}

fn observe(observation: ?Observation, phase: Phase) !void {
    if (observation) |value| try value.visit(value.context, phase);
}

const OwnedSelection = struct {
    arena: std.heap.ArenaAllocator,
    value: startup.Selection,

    fn init(allocator: Allocator, input: startup.Selection) !OwnedSelection {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const mem = arena.allocator();
        const path = if (input.path) |value| try mem.dupe(u8, value) else null;
        const configs = try copyPaths(mem, input.excluded_configs);
        const spools = try copyPaths(mem, input.excluded_spools);
        return .{ .arena = arena, .value = .{ .path = path, .excluded_configs = configs, .excluded_spools = spools } };
    }
    fn deinit(self: *OwnedSelection) void { self.arena.deinit(); self.* = undefined; }
};

fn copyPaths(allocator: Allocator, paths: []const []const u8) ![]const []const u8 {
    // The caller supplies an arena; its owner reclaims partial copies on error.
    const result = try allocator.alloc([]const u8, paths.len);
    for (result, paths) |*out, path| out.* = try allocator.dupe(u8, path);
    return result;
}

/// Temporary owner, never embedded in Loaded/Binding. All selected exclusions
/// must currently exist; no nearest-ancestor or absence proof is manufactured.
const Checkset = struct {
    allocator: Allocator,
    configs: []guard.ExistingPath,
    spools: []guard.ExistingPath,
    config_count: usize = 0,
    spool_count: usize = 0,

    fn open(allocator: Allocator, selection: startup.Selection, observation: ?Observation) !Checkset {
        const configs = try allocator.alloc(guard.ExistingPath, selection.excluded_configs.len);
        errdefer allocator.free(configs);
        const spools = try allocator.alloc(guard.ExistingPath, selection.excluded_spools.len);
        // Ownership of both arrays moves to self before any further failure.
        var self: Checkset = .{ .allocator = allocator, .configs = configs, .spools = spools };
        errdefer {
            self.closePaths();
            allocator.free(spools);
        }
        for (selection.excluded_configs) |path| {
            try observe(observation, .open_exclusion);
            self.configs[self.config_count] = try openExcluded(allocator, path, .pinned_file);
            self.config_count += 1;
        }
        for (selection.excluded_spools) |path| {
            try observe(observation, .open_exclusion);
            self.spools[self.spool_count] = try openExcluded(allocator, path, .directory);
            self.spool_count += 1;
        }
        return self;
    }
    fn openExcluded(allocator: Allocator, path: []const u8, kind: guard.ExistingKind) !guard.ExistingPath {
        return guard.ExistingPath.open(allocator, path, kind) catch |err| switch (err) {
            error.FileNotFound => return error.UnresolvedExclusion,
            else => return err,
        };
    }
    fn closePaths(self: *Checkset) void {
        while (self.spool_count > 0) {
            self.spool_count -= 1;
            self.spools[self.spool_count].deinit();
        }
        while (self.config_count > 0) {
            self.config_count -= 1;
            self.configs[self.config_count].deinit();
        }
    }
    fn deinit(self: *Checkset) void {
        self.closePaths();
        self.allocator.free(self.spools);
        self.allocator.free(self.configs);
        self.* = undefined;
    }
    fn recheck(self: *const Checkset) !void {
        for (self.configs[0..self.config_count]) |*path| try path.recheck();
        for (self.spools[0..self.spool_count]) |*path| try path.recheck();
    }
    fn checkConfig(self: *const Checkset, config: *const guard.ExistingPath) !void {
        for (self.configs[0..self.config_count]) |*excluded| {
            if (sameId(leafId(config), leafId(excluded))) return error.ExcludedConfig;
        }
    }
    fn checkSpool(self: *const Checkset, config: *const guard.ExistingPath, spool: ?*const guard.ExistingPath) !void {
        const native = spool orelse return;
        if (contains(config, leafId(native))) return error.SpoolOverlap;
        for (self.spools[0..self.spool_count]) |*excluded| {
            if (contains(excluded, leafId(native)) or contains(native, leafId(excluded))) return error.SpoolOverlap;
        }
    }
};

fn leafId(path: *const guard.ExistingPath) guard.ObjectId {
    const ids = path.ids();
    return ids[ids.len - 1];
}
fn sameId(left: guard.ObjectId, right: guard.ObjectId) bool {
    return left.kind == right.kind and left.file_index == right.file_index and std.mem.eql(u8, &left.volume_guid, &right.volume_guid);
}
fn contains(path: *const guard.ExistingPath, id: guard.ObjectId) bool {
    for (path.ids()) |candidate| if (sameId(candidate, id)) return true;
    return false;
}

fn qualify(path: *const guard.ExistingPath, kind: private.Kind, user: *const private.CurrentUser, observation: ?Observation) !void {
    try observe(observation, if (kind == .file) .inspect_config else .inspect_spool);
    const proof = try private.inspect(path.handle(), kind, user);
    if (proof.volume_serial != path.serial or proof.file_index != leafId(path).file_index) return error.ConcurrentModification;
}

const Snapshot = struct {
    size: u64,
    write_time: i64,
    change_time: i64,

    fn query(handle: windows.HANDLE, observation: ?Observation) !Snapshot {
        try observe(observation, .query);
        var standard: windows.FILE.STANDARD_INFORMATION = undefined;
        var basic: windows.FILE.BASIC_INFORMATION = undefined;
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        if (windows.ntdll.NtQueryInformationFile(handle, &iosb, &standard, @sizeOf(@TypeOf(standard)), .Standard) != .SUCCESS) return error.ConfigMetadataQueryFailed;
        if (windows.ntdll.NtQueryInformationFile(handle, &iosb, &basic, @sizeOf(@TypeOf(basic)), .Basic) != .SUCCESS) return error.ConfigMetadataQueryFailed;
        if (standard.EndOfFile < 0 or standard.Directory.toBool() or standard.DeletePending.toBool()) return error.ConcurrentModification;
        return .{ .size = @intCast(standard.EndOfFile), .write_time = basic.LastWriteTime, .change_time = basic.ChangeTime };
    }
    fn eql(self: Snapshot, other: Snapshot) bool {
        return self.size == other.size and self.write_time == other.write_time and self.change_time == other.change_time;
    }
};

fn readDocument(allocator: Allocator, handle: windows.HANDLE, observation: ?Observation) ![]u8 {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer {
        std.crypto.secureZero(u8, bytes.allocatedSlice());
        bytes.deinit(allocator);
    }
    const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    var buffer: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    while (true) {
        const available = @min(buffer.len, startup.document_limit + 1 - bytes.items.len);
        try observe(observation, .read);
        const n = native_io.fileRead(file, buffer[0..available]) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        if (n == 0) break;
        try bytes.appendSlice(allocator, buffer[0..n]);
        if (bytes.items.len > startup.document_limit) return error.DocumentTooLarge;
    }
    return bytes.toOwnedSlice(allocator);
}

// MW04D2 frozen test/helper suffix begins here.
const T = struct {
    const a = std.testing.allocator;
    const iog = @import("iog");
    const instance = "01234567-89Ab-cDef-0123-456789AbCdEf";
    const disabled = "{\"schema_version\":1,\"enabled_sources\":[]}";
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcessHandleCount(windows.HANDLE, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetShortPathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetFileTime(windows.HANDLE, ?*[2]u32, ?*[2]u32, ?*[2]u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetFileTime(windows.HANDLE, ?*const [2]u32, ?*const [2]u32, ?*const [2]u32) callconv(.winapi) c_int;
    extern "advapi32" fn ConvertSidToStringSidW(*const anyopaque, *?[*:0]u16) callconv(.winapi) c_int;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, *?*anyopaque, *u32) callconv(.winapi) c_int;
    extern "advapi32" fn GetSecurityDescriptorDacl(*anyopaque, *c_int, *?*anyopaque, *c_int) callconv(.winapi) c_int;
    extern "advapi32" fn SetSecurityInfo(windows.HANDLE, u32, u32, ?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) u32;

    fn native() !void { if (builtin.os.tag != .windows) return error.SkipZigTest; }
    fn handles() !u32 {
        var count: u32 = 0;
        if (GetProcessHandleCount(windows.GetCurrentProcess(), &count) == 0) return error.FixtureHandleCountFailed;
        return count;
    }

    const Fixture = struct {
        arena: std.heap.ArenaAllocator,
        base: []const u8,
        root: []const u8,
        dir: std.Io.Dir,
        user: private.CurrentUser,

        fn init(label: []const u8) !Fixture {
            try native();
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            const mem = arena.allocator();
            var env = try iog.environMap(a);
            defer env.deinit();
            const root = try mem.dupe(u8, env.get("PZ_MW04_FIXTURE_ROOT") orelse return error.MissingProtectedFixture);
            if (!std.fs.path.isAbsolute(root)) return error.InvalidProtectedFixture;
            const parent = try std.Io.Dir.openDirAbsolute(iog.get(), root, .{ .follow_symlinks = false });
            defer parent.close(iog.get());
            const marker = try parent.readFileAlloc(iog.get(), ".mw04-owned-fixture", mem, .limited(128));
            if (!std.mem.eql(u8, marker, "pz-mw04-synthetic-v1\n")) return error.InvalidProtectedFixture;
            const relative = try std.fs.path.join(mem, &.{ "cases", label });
            try parent.createDir(iog.get(), relative, .default_dir);
            const dir = try parent.openDir(iog.get(), relative, .{ .follow_symlinks = false });
            errdefer dir.close(iog.get());
            var user = try private.CurrentUser.init(a);
            errdefer user.deinit();
            const base = try std.fs.path.join(mem, &.{ root, relative });
            return .{ .arena = arena, .base = base, .root = root, .dir = dir, .user = user };
        }
        fn deinit(self: *Fixture) void {
            self.user.deinit();
            self.dir.close(iog.get());
            self.arena.deinit();
        }
        fn path(self: *Fixture, name: []const u8) ![]const u8 {
            return std.fs.path.join(self.arena.allocator(), &.{ self.base, name });
        }
        fn wide(self: *Fixture, name: []const u8) ![:0]u16 {
            return std.unicode.utf8ToUtf16LeAllocZ(self.arena.allocator(), try self.path(name));
        }
        fn write(self: *Fixture, name: []const u8, bytes: []const u8) !void {
            try self.dir.writeFile(iog.get(), .{ .sub_path = name, .data = bytes });
        }
        fn mkdir(self: *Fixture, name: []const u8) !void {
            try self.dir.createDirPath(iog.get(), name);
        }
        fn open(self: *Fixture, name: []const u8, access: u32) !windows.HANDLE {
            const handle = CreateFileW((try self.wide(name)).ptr, access, 7, null, 3, 0x0220_0000, null);
            if (handle == windows.INVALID_HANDLE_VALUE) return error.FixtureOpenFailed;
            return handle;
        }
        fn applyPolicy(self: *Fixture, handle: windows.HANDLE, kind: private.Kind, extra: bool, denied_access: u32) !void {
            var text: ?[*:0]u16 = null;
            if (ConvertSidToStringSidW(self.user.sid.ptr, &text) == 0) return error.FixtureSidConversionFailed;
            defer _ = LocalFree(@ptrCast(text.?));
            const mem = self.arena.allocator();
            const sid = try std.unicode.utf16LeToUtf8Alloc(mem, std.mem.span(text.?));
            const flags: []const u8 = if (kind == .directory) "OICI" else "";
            const denied = if (denied_access != 0) try std.fmt.allocPrint(mem, "(D;;0x{x:0>8};;;{s})", .{ denied_access, sid }) else "";
            const sddl = try std.fmt.allocPrint(mem, "O:{s}D:P{s}(A;{s};FA;;;{s}){s}", .{ sid, denied, flags, sid, if (extra) "(A;;FA;;;SY)" else "" });
            const wide_sddl = try std.unicode.utf8ToUtf16LeAllocZ(mem, sddl);
            var descriptor: ?*anyopaque = null;
            var size: u32 = 0;
            if (ConvertStringSecurityDescriptorToSecurityDescriptorW(wide_sddl.ptr, 1, &descriptor, &size) == 0) return error.FixtureDescriptorConversionFailed;
            defer _ = LocalFree(descriptor);
            var present: c_int = 0;
            var defaulted: c_int = 0;
            var dacl: ?*anyopaque = null;
            if (GetSecurityDescriptorDacl(descriptor.?, &present, &dacl, &defaulted) == 0 or present == 0) return error.FixtureDaclFailed;
            if (SetSecurityInfo(handle, 1, 0x8000_0004, null, null, dacl, null) != 0) return error.FixtureSetSecurityFailed;
            if (!extra and denied_access == 0) _ = try private.inspect(handle, kind, &self.user);
        }
        fn policy(self: *Fixture, name: []const u8, kind: private.Kind, extra: bool) !void {
            const handle = try self.open(name, 0x0006_0080);
            defer windows.CloseHandle(handle);
            try self.applyPolicy(handle, kind, extra, 0);
        }
        fn file(self: *Fixture, name: []const u8, bytes: []const u8) !void {
            try self.write(name, bytes);
            try self.policy(name, .file, false);
        }
        fn directory(self: *Fixture, name: []const u8) !void {
            try self.mkdir(name);
            try self.policy(name, .directory, false);
        }
        fn document(self: *Fixture, enabled: bool, spool: ?[]const u8) ![]const u8 {
            if (spool) |name| return std.json.Stringify.valueAlloc(self.arena.allocator(), .{
                .schema_version = @as(u32, 1), .enabled_sources = if (enabled) @as([]const []const u8, &.{"pz"}) else &.{},
                .source_instance_id = instance, .spool_dir = try self.path(name),
            }, .{});
            return disabled;
        }
        fn unchanged(self: *Fixture, name: []const u8, bytes: []const u8) !void {
            const actual = try self.dir.readFileAlloc(iog.get(), name, a, .limited(70000));
            defer a.free(actual);
            try std.testing.expectEqualStrings(bytes, actual);
        }
        fn rename(self: *Fixture, from: []const u8, to: []const u8) !void {
            if (MoveFileExW((try self.wide(from)).ptr, (try self.wide(to)).ptr, 1) == 0) return error.FixtureRenameFailed;
        }
        fn canWrite(self: *Fixture, name: []const u8) !bool {
            const handle = CreateFileW((try self.wide(name)).ptr, 0x4000_0000, 7, null, 3, 0x0020_0000, null);
            if (handle == windows.INVALID_HANDLE_VALUE) {
                try std.testing.expectEqual(windows.Win32Error.SHARING_VIOLATION, windows.GetLastError());
                return false;
            }
            windows.CloseHandle(handle);
            return true;
        }
        fn blockedRename(self: *Fixture, from: []const u8, to: []const u8) !void {
            try std.testing.expectEqual(@as(c_int, 0), MoveFileExW((try self.wide(from)).ptr, (try self.wide(to)).ptr, 1));
            try std.testing.expectEqual(windows.Win32Error.SHARING_VIOLATION, windows.GetLastError());
        }
        fn blockedDelete(self: *Fixture, name: []const u8) !void {
            try std.testing.expectEqual(@as(c_int, 0), DeleteFileW((try self.wide(name)).ptr));
            try std.testing.expectEqual(windows.Win32Error.SHARING_VIOLATION, windows.GetLastError());
        }
    };

    const Probe = struct {
        visits: [@typeInfo(Phase).@"enum".field_names.len]usize = @splat(0),
        fail: ?Phase = null,
        fail_at: usize = 1,
        fixture: ?*Fixture = null,
        mutate: bool = false,
        mutate_time: bool = false,
        held_foreign: ?struct { from: []const u8, to: []const u8 } = null,
        fn observation(self: *Probe) Observation { return .{ .context = self, .visit = visit }; }
        fn visit(context: *anyopaque, phase: Phase) !void {
            const self: *Probe = @ptrCast(@alignCast(context));
            self.visits[@intFromEnum(phase)] += 1;
            if (self.fail == phase and self.count(phase) == self.fail_at) return error.InjectedNativeFailure;
            if (self.mutate and phase == .after_read) try self.fixture.?.policy("native/config.json", .file, true);
            if (phase == .before_publish) {
                if (self.held_foreign) |paths| try self.fixture.?.blockedRename(paths.from, paths.to);
            }
            if (self.mutate_time and phase == .after_read) {
                const handle = try self.fixture.?.open("native/config.json", 0x0180);
                defer windows.CloseHandle(handle);
                var stamp: [2]u32 = undefined;
                if (GetFileTime(handle, null, null, &stamp) == 0) return error.FixtureTimeQueryFailed;
                const next = (@as(u64, stamp[1]) << 32 | stamp[0]) + 10_000_000;
                stamp = .{ @truncate(next), @truncate(next >> 32) };
                if (SetFileTime(handle, null, null, &stamp) == 0) return error.FixtureTimeMutationUnavailable;
            }
        }
        fn count(self: *const Probe, phase: Phase) usize { return self.visits[@intFromEnum(phase)]; }
        fn total(self: *const Probe) usize { var sum: usize = 0; for (self.visits) |n| sum += n; return sum; }
    };

    fn rejected(expected: anyerror, allocator: Allocator, selection: startup.Selection, probe: ?*Probe) !void {
        if (loadObserved(allocator, selection, if (probe) |p| p.observation() else null)) |value| {
            var loaded = value;
            loaded.deinit();
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(expected, @as(anyerror, err));
    }
    fn outcome(selection: startup.Selection, probe: *Probe) []const u8 {
        var loaded = loadObserved(a, selection, probe.observation()) catch |err| return @errorName(err);
        loaded.deinit();
        return "accepted";
    }
    fn setup(f: *Fixture) ![]const u8 {
        try f.directory("native");
        try f.directory("spool");
        const bytes = try f.document(true, "spool");
        try f.file("native/config.json", bytes);
        return bytes;
    }
    fn warm(f: *Fixture) !void {
        // Warm required native/Io runtime before handle/allocation leak baselines.
        var user = try private.CurrentUser.init(a);
        defer user.deinit();
        const handle = try f.open("native/config.json", 0x0002_0080);
        defer windows.CloseHandle(handle);
        _ = try private.inspect(handle, .file, &user);
        const bytes = try f.dir.readFileAlloc(iog.get(), "native/config.json", a, .limited(65537));
        defer a.free(bytes);
        var prepared = try startup.prepare(a, .{ .path = try f.path("native/config.json"), .bytes = bytes });
        defer prepared.deinit();
        var existing = try guard.ExistingPath.open(a, try f.path("native/config.json"), .read_file);
        defer existing.deinit();
        try existing.recheck();
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, failing.allocator().alloc(u8, 1));
    }
};

// Break caught: absent selection accidentally discovers or queries native state.
test "MW04D2 absent selection owns disabled output without native access" {
    var probe: T.Probe = .{};
    var loaded = blk: {
        const excluded = try T.a.dupe(u8, "C:/nonexistent-mw04d2/pi-config.json");
        defer T.a.free(excluded);
        const value = try loadObserved(T.a, .{ .excluded_configs = &.{excluded} }, probe.observation());
        @memset(excluded, 'x');
        break :blk value;
    };
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 0), probe.total());
    try std.testing.expect(loaded.binding == null);
    try std.testing.expect(loaded.prepared.path == null);
    try std.testing.expectEqual(@as(usize, 0), loaded.prepared.config.enabled_sources.len);
    try std.testing.expectEqualStrings("C:/nonexistent-mw04d2/pi-config.json", loaded.prepared.excluded_configs[0]);
    try loaded.recheck();
    try T.rejected(error.InvalidPath, T.a, .{ .path = "C:relative" }, &probe);
    try T.rejected(error.InvalidPath, T.a, .{ .excluded_spools = &.{"\\\\server\\share\\spool"} }, &probe);
    try T.rejected(error.ExcludedConfig, T.a, .{ .path = "C:/Native/Config.json", .excluded_configs = &.{"c:\\native\\config.JSON"} }, &probe);
    try std.testing.expectEqual(@as(usize, 0), probe.total());
}

// Break caught: selected bytes or path metadata borrow input, mint a new UUID,
// omit private inspection, or release the native config/spool chains early.
test "MW04D2 selected private installation owns parser values and native pins" {
    var f = try T.Fixture.init("mw04d2-owned");
    defer f.deinit();
    const original = try T.setup(&f);
    try f.mkdir("foreign");
    try f.file("foreign/pi.json", "foreign-payload-not-native\n");
    var probe: T.Probe = .{};
    var loaded = blk: {
        const path = try T.a.dupe(u8, try f.path("native/config.json"));
        defer T.a.free(path);
        const excluded = try T.a.dupe(u8, try f.path("foreign/pi.json"));
        defer T.a.free(excluded);
        const value = try loadObserved(T.a, .{ .path = path, .excluded_configs = &.{excluded} }, probe.observation());
        @memset(path, 'x');
        @memset(excluded, 'x');
        break :blk value;
    };
    var active = true;
    defer if (active) loaded.deinit();
    const cfg = loaded.prepared.config;
    const summary = try std.fmt.allocPrint(T.a, "schema={d} source={s} instance={s} config_private={} spool_private={} read={} spool_open={}", .{
        cfg.schema_version, cfg.enabled_sources[0], cfg.source_instance_id,
        (try private.inspect(loaded.binding.?.config.handle(), .file, &f.user)).kind == .file,
        (try private.inspect(loaded.binding.?.spool.?.handle(), .directory, &f.user)).kind == .directory,
        probe.count(.read) > 0, probe.count(.open_spool) > 0,
    });
    defer T.a.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "schema=1 source=pz instance=01234567-89Ab-cDef-0123-456789AbCdEf config_private=true spool_private=true read=true spool_open=true"
    ).expectEqual(summary);
    try std.testing.expectEqualStrings(try f.path("spool"), cfg.spool_dir);
    try std.testing.expectEqualStrings(try f.path("native/config.json"), loaded.prepared.path.?);
    try std.testing.expectEqualStrings(try f.path("foreign/pi.json"), loaded.prepared.excluded_configs[0]);
    try loaded.recheck();
    try loaded.recheck();
    try f.blockedRename("native/config.json", "native/moved.json");
    try f.blockedRename("native", "native-moved");
    try f.blockedRename("spool", "spool-moved");
    try f.blockedDelete("native/config.json");
    try std.testing.expect(!try f.canWrite("native/config.json"));
    try f.unchanged("native/config.json", original);
    try f.unchanged("foreign/pi.json", "foreign-payload-not-native\n");
    loaded.deinit();
    active = false;
    try std.testing.expect(try f.canWrite("native/config.json"));
    var again = try load(T.a, .{ .path = try f.path("native/config.json") });
    try std.testing.expectEqualStrings(T.instance, again.prepared.config.source_instance_id);
    again.deinit();
    try f.rename("native/config.json", "native/moved.json");
    try f.rename("native", "native-moved");
    try f.rename("spool", "spool-moved");
}

// Break caught: reading an unbounded document, changing parser semantics, or
// treating a selected disabled document as permission to skip native binding.
test "MW04D2 bounded documents and disabled selections retain strict parsing" {
    var f = try T.Fixture.init("mw04d2-documents");
    defer f.deinit();
    try f.directory("spool");
    const padded = try T.a.alloc(u8, 65537);
    defer T.a.free(padded);
    @memset(padded, ' ');
    @memcpy(padded[0..T.disabled.len], T.disabled);
    try f.file("exact.json", padded[0..65536]);
    {
        var loaded = try load(T.a, .{ .path = try f.path("exact.json") });
        defer loaded.deinit();
        try std.testing.expect(loaded.binding != null);
        try std.testing.expect(loaded.binding.?.spool == null);
        try std.testing.expectEqual(@as(usize, 0), loaded.prepared.config.enabled_sources.len);
    }
    @memset(padded, 0xff); // over-limit wins even though the bytes are invalid
    try f.file("large.json", padded);
    try T.rejected(error.DocumentTooLarge, T.a, .{ .path = try f.path("large.json") }, null);
    const cases = [_]struct { name: []const u8, bytes: []const u8, err: anyerror }{
        .{ .name = "utf8.json", .bytes = "\xff", .err = error.InvalidDocument },
        .{ .name = "syntax.json", .bytes = "{", .err = error.InvalidDocument },
        .{ .name = "schema.json", .bytes = "{\"schema_version\":2,\"enabled_sources\":[]}", .err = error.UnsupportedSchema },
        .{ .name = "path.json", .bytes = "{\"schema_version\":1,\"enabled_sources\":[],\"spool_dir\":\"relative\"}", .err = error.InvalidPath },
        .{ .name = "duplicate.json", .bytes = "{\"schema_version\":1,\"schema_version\":1,\"enabled_sources\":[]}", .err = error.InvalidDocument },
    };
    for (cases) |case| {
        try f.file(case.name, case.bytes);
        try T.rejected(case.err, T.a, .{ .path = try f.path(case.name) }, null);
        try f.rename(case.name, "checked.json");
    }
    const disabled_spool = try f.document(false, "spool");
    try f.file("disabled.json", disabled_spool);
    {
        var loaded = try load(T.a, .{ .path = try f.path("disabled.json") });
        defer loaded.deinit();
        try std.testing.expectEqual(@as(usize, 0), loaded.prepared.config.enabled_sources.len);
        try std.testing.expect(loaded.binding.?.spool != null);
        try f.blockedRename("spool", "spool-moved");
    }
    try f.policy("spool", .directory, true);
    try T.rejected(error.PrivatePolicyRejected, T.a, .{ .path = try f.path("disabled.json") }, null);
    try f.unchanged("disabled.json", disabled_spool);
    try f.rename("spool", "spool-moved");
    const missing_spool = try f.document(false, "not-created-spool");
    try f.file("missing-spool.json", missing_spool);
    try T.rejected(error.FileNotFound, T.a, .{ .path = try f.path("missing-spool.json") }, null);
    try std.testing.expectError(error.FileNotFound, guard.ExistingPath.open(T.a, try f.path("not-created-spool"), .directory));
}

// Break caught: first payload read preceding real security/link qualification.
test "MW04D2 actual unsafe ACL hardlink reparse and kinds refuse before payload" {
    var f = try T.Fixture.init("mw04d2-private-refusal");
    defer f.deinit();
    _ = try T.setup(&f);
    try f.file("unsafe.json", T.disabled);
    try f.policy("unsafe.json", .file, true);
    try f.file("linked.json", T.disabled);
    try guard.makeHardLink(T.a, f.dir, "linked.json", "alias.json");
    try f.directory("wrong-kind");
    try guard.makeJunction(T.a, f.dir, "leaf-link", try f.path("native"));
    const cases = [_]struct { name: []const u8, err: anyerror }{
        .{ .name = "unsafe.json", .err = error.PrivatePolicyRejected },
        .{ .name = "linked.json", .err = error.AccessDenied },
        .{ .name = "wrong-kind", .err = error.IsDir },
    };
    for (cases) |case| {
        var probe: T.Probe = .{};
        try T.rejected(case.err, T.a, .{ .path = try f.path(case.name) }, &probe);
        try std.testing.expectEqual(@as(usize, 0), probe.count(.read));
    }
    var reparse_probe: T.Probe = .{};
    const reparse = T.outcome(.{ .path = try f.path("leaf-link") }, &reparse_probe);
    try std.testing.expect(std.mem.eql(u8, reparse, "SymLinkLoop") or std.mem.eql(u8, reparse, "AccessDenied") or std.mem.eql(u8, reparse, "IsDir"));
    try std.testing.expectEqual(@as(usize, 0), reparse_probe.count(.read));
    var sibling = try load(T.a, .{ .path = try f.path("native/config.json") });
    sibling.deinit();
    try f.unchanged("unsafe.json", T.disabled);
    try f.unchanged("linked.json", T.disabled);
}

// Break caught: a successful parse being published after an observed ACL change.
test "MW04D2 final private reinspection refuses actual postread ACL mutation" {
    var f = try T.Fixture.init("mw04d2-acl-change");
    defer f.deinit();
    const bytes = try T.setup(&f);
    var probe: T.Probe = .{ .fixture = &f, .mutate = true };
    try T.rejected(error.PrivatePolicyRejected, T.a, .{ .path = try f.path("native/config.json") }, &probe);
    try std.testing.expect(probe.count(.read) > 0);
    try f.unchanged("native/config.json", bytes);
    try f.rename("native/config.json", "native/released.json");
    try f.rename("spool", "released-spool");
}

// Break caught: ignoring a same-handle metadata change across the read snapshot.
test "MW04D2 observed samefile metadata mutation returns ConcurrentModification" {
    var f = try T.Fixture.init("mw04d2-time-change");
    defer f.deinit();
    const bytes = try T.setup(&f);
    var probe: T.Probe = .{ .fixture = &f, .mutate_time = true };
    try T.rejected(error.ConcurrentModification, T.a, .{ .path = try f.path("native/config.json") }, &probe);
    try std.testing.expect(probe.count(.read) > 0);
    try f.unchanged("native/config.json", bytes);
    try f.rename("native/config.json", "native/released.json");
}

// Break caught: silently omitting missing foreign exclusions or collapsing
// access/sharing failures into absence, including during later recheck.
test "MW04D2 exclusions require existing leaf and intermediate with distinct failures" {
    var f = try T.Fixture.init("mw04d2-exclusion-errors");
    defer f.deinit();
    _ = try T.setup(&f);
    const config = try f.path("native/config.json");
    const missing_file = try f.path("missing.json");
    const missing_dir = try f.path("missing-spool");
    const missing_middle = try f.path("absent/child.json");
    for ([_][]const u8{ missing_file, missing_middle }) |path| {
        var probe: T.Probe = .{};
        try T.rejected(error.UnresolvedExclusion, T.a, .{ .path = config, .excluded_configs = &.{path} }, &probe);
        try std.testing.expectEqual(@as(usize, 0), probe.count(.read));
    }
    try f.file("foreign.json", "do-not-read\n");
    const acl_handle = try f.open("foreign.json", 0x0006_0080);
    {
        defer windows.CloseHandle(acl_handle);
        const denied_checks: anyerror!void = checks: {
            // Parent LIST_DIRECTORY can grant attribute access; deny SYNCHRONIZE.
            f.applyPolicy(acl_handle, .file, false, 0x0010_0000) catch |err| break :checks err;
            const foreign = f.path("foreign.json") catch |err| break :checks err;
            if (guard.ExistingPath.open(T.a, foreign, .pinned_file)) |value| {
                var unexpected = value;
                unexpected.deinit();
                break :checks error.TestUnexpectedResult;
            } else |err| {
                std.testing.expectEqual(@as(anyerror, error.AccessDenied), err) catch |failure| break :checks failure;
            }
            var probe: T.Probe = .{};
            // Preserve the actual guard access failure; never relabel as missing.
            T.rejected(error.AccessDenied, T.a, .{ .path = config, .excluded_configs = &.{foreign} }, &probe) catch |err| break :checks err;
            std.testing.expectEqual(@as(usize, 0), probe.count(.read)) catch |err| break :checks err;
            break :checks {};
        };
        // Restore through the retained handle before propagating any failed check.
        try f.applyPolicy(acl_handle, .file, false, 0);
        try denied_checks;
    }
    try T.rejected(error.UnresolvedExclusion, T.a, .{ .path = config, .excluded_spools = &.{missing_dir} }, null);
    try T.rejected(error.UnresolvedExclusion, T.a, .{ .path = config, .excluded_spools = &.{try f.path("absent/child")} }, null);
    // A real DELETE-access handle conflicts with the guard's no-DELETE sharing.
    // A metadata-only share=0 handle would not prove this Windows boundary.
    const exclusive = T.CreateFileW((try f.wide("foreign.json")).ptr, 0x0001_0000, 7, null, 3, 0x0020_0000, null);
    if (exclusive == windows.INVALID_HANDLE_VALUE) return error.FixtureExclusiveOpenFailed;
    {
        defer windows.CloseHandle(exclusive);
        var probe: T.Probe = .{};
        try T.rejected(error.FileBusy, T.a, .{ .path = config, .excluded_configs = &.{try f.path("foreign.json")} }, &probe);
        try std.testing.expectEqual(@as(usize, 0), probe.count(.read));
    }
    try f.unchanged("foreign.json", "do-not-read\n");
    try f.rename("foreign.json", "foreign-released.json");
    try f.rename("native", "native-released");
}

// Break caught: falling back to an unpinned metadata open when foreign read
// permission is denied. Pin capability must not become foreign payload I/O.
test "MW04D2 foreign pinned file denies READ_DATA before native payload reads" {
    var f = try T.Fixture.init("mw04d2-foreign-read-denied");
    defer f.deinit();
    _ = try T.setup(&f);
    const config = try f.path("native/config.json");
    try f.file("foreign.json", "foreign-unread-payload\n");
    const foreign = try f.path("foreign.json");
    const acl_handle = try f.open("foreign.json", 0x0006_0080);
    {
        defer windows.CloseHandle(acl_handle);
        const denied_checks: anyerror!void = checks: {
            f.applyPolicy(acl_handle, .file, true, 1) catch |err| break :checks err;
            if (guard.ExistingPath.open(T.a, foreign, .pinned_file)) |value| {
                var unexpected = value;
                unexpected.deinit();
                break :checks error.TestUnexpectedResult;
            } else |err| {
                std.testing.expectEqual(@as(anyerror, error.AccessDenied), err) catch |failure| break :checks failure;
            }
            var probe: T.Probe = .{};
            T.rejected(error.AccessDenied, T.a, .{ .path = config, .excluded_configs = &.{foreign} }, &probe) catch |err| break :checks err;
            std.testing.expectEqual(@as(usize, 0), probe.count(.read)) catch |err| break :checks err;
            break :checks {};
        };
        // Restoration is attempted even if denial setup or an assertion failed.
        try f.applyPolicy(acl_handle, .file, false, 0);
        try denied_checks;
    }
    try f.unchanged("foreign.json", "foreign-unread-payload\n");
    try f.rename("foreign.json", "foreign-released.json");
    try f.rename("native", "native-released");
}

// Break caught: comparing display prefixes rather than object ancestry, or
// following a junction in any config/spool/foreign component.
test "MW04D2 links at first middle and leaf refuse with target sentinel intact" {
    var f = try T.Fixture.init("mw04d2-linked-walks");
    defer f.deinit();
    _ = try T.setup(&f);
    try f.directory("target");
    try f.directory("target/middle");
    try f.directory("target/middle/end");
    try f.file("target/middle/end/config.json", T.disabled);
    try f.file("target/sentinel", "outside-unchanged\n");
    try guard.makeJunction(T.a, f.dir, "first", try f.path("target"));
    try f.mkdir("walk");
    try guard.makeJunction(T.a, f.dir, "walk/middle", try f.path("target/middle"));
    try f.mkdir("walk/plain");
    try guard.makeJunction(T.a, f.dir, "walk/plain/end", try f.path("target/middle/end"));
    const directories = [_][]const u8{ "first", "walk/middle", "walk/plain/end" };
    const config_paths = [_][]const u8{ "first/middle/end/config.json", "walk/middle/end/config.json", "walk/plain/end/config.json" };
    for (directories, config_paths, 0..) |directory, config_path, index| {
        var probe: T.Probe = .{};
        const cfg_result = T.outcome(.{ .path = try f.path(config_path) }, &probe);
        try std.testing.expect(std.mem.eql(u8, cfg_result, "SymLinkLoop") or std.mem.eql(u8, cfg_result, "AccessDenied"));
        try std.testing.expectEqual(@as(usize, 0), probe.count(.read));
        const doc = try f.document(false, directory);
        const name = try std.fmt.allocPrint(f.arena.allocator(), "spool-case-{d}.json", .{index});
        try f.file(name, doc);
        var spool_probe: T.Probe = .{};
        const spool_result = T.outcome(.{ .path = try f.path(name) }, &spool_probe);
        try std.testing.expect(std.mem.eql(u8, spool_result, "SymLinkLoop") or std.mem.eql(u8, spool_result, "AccessDenied"));
        var foreign_probe: T.Probe = .{};
        const foreign_result = T.outcome(.{ .path = try f.path("native/config.json"), .excluded_configs = &.{try f.path(config_path)} }, &foreign_probe);
        try std.testing.expect(std.mem.eql(u8, foreign_result, "SymLinkLoop") or std.mem.eql(u8, foreign_result, "AccessDenied"));
        try std.testing.expectEqual(@as(usize, 0), foreign_probe.count(.read));
        var foreign_spool_probe: T.Probe = .{};
        const foreign_spool_result = T.outcome(.{ .path = try f.path("native/config.json"), .excluded_spools = &.{try f.path(directory)} }, &foreign_spool_probe);
        try std.testing.expect(std.mem.eql(u8, foreign_spool_result, "SymLinkLoop") or std.mem.eql(u8, foreign_spool_result, "AccessDenied"));
    }
    try f.unchanged("target/sentinel", "outside-unchanged\n");
    try f.unchanged("target/middle/end/config.json", T.disabled);
}

// Break caught: failure to reject shared native state or false overlap for a
// sibling with the same text prefix. These are real object/ancestry fixtures;
// junction refusal is tested separately and is never called identity evidence.
test "MW04D2 config exclusion and both spool ancestry directions reject siblings pass" {
    var f = try T.Fixture.init("mw04d2-overlap");
    defer f.deinit();
    _ = try T.setup(&f);
    try f.directory("spool/child");
    try f.directory("spool2");
    try f.directory("sibling");
    const config = try f.path("native/config.json");
    const alias = try T.a.dupe(u8, config);
    defer T.a.free(alias);
    for (alias) |*byte| byte.* = if (byte.* == '\\') '/' else std.ascii.toUpper(byte.*);
    var probe: T.Probe = .{};
    try T.rejected(error.ExcludedConfig, T.a, .{ .path = config, .excluded_configs = &.{alias} }, &probe);
    try std.testing.expectEqual(@as(usize, 0), probe.count(.read));
    try T.rejected(error.SpoolOverlap, T.a, .{ .path = config, .excluded_spools = &.{try f.path("spool/child")} }, null);
    try T.rejected(error.SpoolOverlap, T.a, .{ .path = config, .excluded_spools = &.{f.base} }, null);
    var disjoint = try load(T.a, .{ .path = config, .excluded_spools = &.{ try f.path("spool2"), try f.path("sibling") } });
    try disjoint.recheck();
    disjoint.deinit();
    const under_spool = try f.document(false, "native");
    try f.file("native/under.json", under_spool);
    try T.rejected(error.SpoolOverlap, T.a, .{ .path = try f.path("native/under.json") }, null);
    // Independently observe actual same-object IDs through harmless case/slash aliases.
    var original = try guard.ExistingPath.open(T.a, config, .pinned_file);
    defer original.deinit();
    var aliased = try guard.ExistingPath.open(T.a, alias, .pinned_file);
    defer aliased.deinit();
    try std.testing.expectEqualSlices(u8, &original.ids()[0].volume_guid, &aliased.ids()[0].volume_guid);
    try std.testing.expectEqual(original.ids()[original.ids().len - 1].file_index, aliased.ids()[aliased.ids().len - 1].file_index);
}

// Break caught: foreign handles surviving publication, stale IDs surviving
// recheck, or error exits leaking their freshly acquired temporary checkset.
test "MW04D2 temporary exclusions release and fresh recheck accepts benign replacement" {
    var f = try T.Fixture.init("mw04d2-temporary");
    defer f.deinit();
    _ = try T.setup(&f);
    try f.directory("foreign-only");
    try f.directory("foreign-only/pi-spool");
    try f.file("foreign-only/pi.json", "old-foreign-secret\n");
    try f.file("replacement.json", "new-foreign-secret\n");
    // Foreign ACL need not meet the caller-private native policy.
    try f.policy("foreign-only/pi.json", .file, true);
    try f.policy("foreign-only/pi-spool", .directory, true);
    var pin_probe: T.Probe = .{
        .fixture = &f,
        .held_foreign = .{ .from = "foreign-only/pi.json", .to = "foreign-only/held-moved.json" },
    };
    var loaded = blk: {
        const excluded_config = try T.a.dupe(u8, try f.path("foreign-only/pi.json"));
        defer T.a.free(excluded_config);
        const excluded_spool = try T.a.dupe(u8, try f.path("foreign-only/pi-spool"));
        defer T.a.free(excluded_spool);
        const value = try loadObserved(T.a, .{ .path = try f.path("native/config.json"), .excluded_configs = &.{excluded_config}, .excluded_spools = &.{excluded_spool} }, pin_probe.observation());
        @memset(excluded_config, 'x');
        @memset(excluded_spool, 'x');
        break :blk value;
    };
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), pin_probe.count(.before_publish));
    // Actual replace-existing is the Pi atomic config update shape.
    try f.rename("replacement.json", "foreign-only/pi.json");
    try f.unchanged("foreign-only/pi.json", "new-foreign-secret\n");
    try loaded.recheck();
    const held_baseline = try T.handles();
    try f.rename("foreign-only", "foreign-old");
    try f.directory("foreign-only");
    try f.directory("foreign-only/pi-spool");
    try f.file("foreign-only/pi.json", "third-foreign-secret\n");
    try loaded.recheck();
    try loaded.recheck();
    // Native binding is still retained while foreign leaf/unique branch moves.
    try f.blockedRename("native", "native-moved");
    try f.blockedRename("spool", "spool-moved");
    try std.testing.expect(!try f.canWrite("native/config.json"));
    try f.rename("foreign-only/pi-spool", "foreign-only/old-spool");
    try guard.makeJunction(T.a, f.dir, "foreign-only/pi-spool", try f.path("spool"));
    if (loaded.recheck()) |_| return error.TestUnexpectedResult else |err| {
        try std.testing.expect(err == error.SymLinkLoop or err == error.AccessDenied);
    }
    try std.testing.expectEqual(held_baseline, try T.handles());
    // This is link refusal, not an asserted overlap-specific error.
    try f.rename("foreign-only", "foreign-linked");
    try std.testing.expectError(error.UnresolvedExclusion, loaded.recheck());
    try std.testing.expectEqual(held_baseline, try T.handles());
    try f.rename("foreign-old", "foreign-only");
    try loaded.recheck();
    try f.unchanged("foreign-only/pi.json", "new-foreign-secret\n");
    try f.rename("foreign-only", "foreign-final");
    try f.unchanged("foreign-final/pi.json", "new-foreign-secret\n");
}

// Break caught: failing an operation publishes a partial owner or leaves a
// config/spool/foreign handle preventing later fixture namespace operations.
test "MW04D2 native operation failures reclaim partial opens reads and checksets" {
    var f = try T.Fixture.init("mw04d2-native-errors");
    defer f.deinit();
    _ = try T.setup(&f);
    try f.directory("foreign");
    try f.directory("foreign/pi-spool");
    try f.file("foreign/pi.json", "foreign-content\n");
    const selection: startup.Selection = .{ .path = try f.path("native/config.json"), .excluded_configs = &.{try f.path("foreign/pi.json")}, .excluded_spools = &.{try f.path("foreign/pi-spool")} };
    try T.warm(&f);
    const baseline = try T.handles();
    for (std.enums.values(Phase)) |phase| {
        var probe: T.Probe = .{ .fail = phase };
        try T.rejected(error.InjectedNativeFailure, T.a, selection, &probe);
        try std.testing.expectEqual(@as(usize, 1), probe.count(phase));
        try std.testing.expectEqual(baseline, try T.handles());
        try f.rename("native", "native-check");
        try f.rename("native-check", "native");
        try f.rename("spool", "spool-check");
        try f.rename("spool-check", "spool");
        try f.rename("foreign", "foreign-check");
        try f.rename("foreign-check", "foreign");
    }
    // Fail the second same-handle query / second privacy inspection, after read.
    for ([_]Phase{ .query, .inspect_config }) |phase| {
        var probe: T.Probe = .{ .fail = phase, .fail_at = 2 };
        try T.rejected(error.InjectedNativeFailure, T.a, selection, &probe);
        try std.testing.expectEqual(@as(usize, 2), probe.count(phase));
        try std.testing.expect(probe.count(.read) > 0);
        try std.testing.expectEqual(baseline, try T.handles());
    }
    try f.unchanged("foreign/pi.json", "foreign-content\n");
}

// Break caught: any load allocation error leaking bytes or a partially opened
// chain. Sweep terminates at genuine success; success never skips balance checks.
test "MW04D2 allocation traversal terminates with balanced bytes and handles" {
    var f = try T.Fixture.init("mw04d2-allocations");
    defer f.deinit();
    _ = try T.setup(&f);
    try f.directory("foreign");
    try f.directory("foreign/pi-spool");
    try f.file("foreign/pi.json", "excluded-payload\n");
    const selection: startup.Selection = .{ .path = try f.path("native/config.json"), .excluded_configs = &.{try f.path("foreign/pi.json")}, .excluded_spools = &.{try f.path("foreign/pi-spool")} };
    try T.warm(&f);
    const baseline = try T.handles();
    var reached_success = false;
    for (0..512) |fail_index| {
        var failing = std.testing.FailingAllocator.init(T.a, .{ .fail_index = fail_index });
        if (load(failing.allocator(), selection)) |value| {
            var loaded = value;
            loaded.deinit();
            try std.testing.expect(!failing.has_induced_failure);
            reached_success = true;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, @as(anyerror, err));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(baseline, try T.handles());
        try f.rename("foreign", "foreign-check");
        try f.rename("foreign-check", "foreign");
        try f.rename("native/config.json", "native/check.json");
        try f.rename("native/check.json", "native/config.json");
        if (reached_success) break;
    }
    try std.testing.expect(reached_success);
    try f.rename("native", "native-released");
    try f.rename("spool", "spool-released");
    try f.unchanged("foreign/pi.json", "excluded-payload\n");
}

// Break caught: a fallible fresh recheck leaking its temporary chains or freeing
// native owner state that must survive the refused observation.
test "MW04D2 fresh recheck allocation errors release temporary chains" {
    var f = try T.Fixture.init("mw04d2-recheck-allocations");
    defer f.deinit();
    _ = try T.setup(&f);
    try f.directory("foreign");
    try f.directory("foreign/pi-spool");
    try f.file("foreign/pi.json", "retained-foreign\n");
    const selection: startup.Selection = .{ .path = try f.path("native/config.json"), .excluded_configs = &.{try f.path("foreign/pi.json")}, .excluded_spools = &.{try f.path("foreign/pi-spool")} };
    try T.warm(&f);
    const baseline = try T.handles();
    var succeeded = false;
    for (0..256) |index| {
        var failing = std.testing.FailingAllocator.init(T.a, .{});
        var loaded = try load(failing.allocator(), selection);
        var active = true;
        defer if (active) loaded.deinit();
        const held = try T.handles();
        const live_bytes = failing.allocated_bytes - failing.freed_bytes;
        failing.fail_index = failing.alloc_index + index;
        if (loaded.recheck()) |_| {
            try std.testing.expect(!failing.has_induced_failure);
            succeeded = true;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, @as(anyerror, err));
        try std.testing.expectEqual(held, try T.handles());
        try std.testing.expectEqual(live_bytes, failing.allocated_bytes - failing.freed_bytes);
        try f.rename("foreign", "foreign-check");
        try f.rename("foreign-check", "foreign");
        try f.blockedRename("native", "native-check");
        loaded.deinit();
        active = false;
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(baseline, try T.handles());
        if (succeeded) break;
    }
    try std.testing.expect(succeeded);
    try f.rename("native", "native-released");
    try f.rename("spool", "spool-released");
    try f.unchanged("foreign/pi.json", "retained-foreign\n");
}

// Break caught: a real short-name alias bypassing the config identity check.
// No DOS mapping is created. Unavailable 8.3 is explicitly reported, not faked.
test "MW04D2 actual shortname alias exclusion when available" {
    var f = try T.Fixture.init("mw04d2-shortname");
    defer f.deinit();
    try f.file("long-native-activity-configuration.json", T.disabled);
    const normal = try f.path("long-native-activity-configuration.json");
    var buffer: [4096]u16 = undefined;
    const count = T.GetShortPathNameW((try f.wide("long-native-activity-configuration.json")).ptr, &buffer, buffer.len);
    if (count == 0 or count >= buffer.len) {
        std.debug.print("MW04D2 LIMIT: actual 8.3 alias unavailable; drive-alias mapping is not provisioned by this fixture.\n", .{});
        return error.SkipZigTest;
    }
    const alias = try std.unicode.utf16LeToUtf8Alloc(T.a, buffer[0..count]);
    defer T.a.free(alias);
    const normalized = try T.a.dupe(u8, normal);
    defer T.a.free(normalized);
    for (normalized) |*byte| if (byte.* == '/') { byte.* = '\\'; };
    if (std.ascii.eqlIgnoreCase(alias, normalized)) {
        std.debug.print("MW04D2 LIMIT: NTFS returned unchanged spelling, no actual 8.3 alias; drive-alias mapping not provisioned.\n", .{});
        return error.SkipZigTest;
    }
    var probe: T.Probe = .{};
    try T.rejected(error.ExcludedConfig, T.a, .{ .path = normal, .excluded_configs = &.{alias} }, &probe);
    try std.testing.expectEqual(@as(usize, 0), probe.count(.read));
    try f.unchanged("long-native-activity-configuration.json", T.disabled);
}
