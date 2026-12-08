//! Comptime tool registry: kind-keyed dispatch table generation.
const std = @import("std");

/// The per-session set of tools `tool_search` activated.
///
/// Pi 1.4.0 `setActiveTools` (`extensions/tool-search/tool.js:151`): the tools a
/// search matched are activated, so they are declared to the model from the
/// **next** model call on. The set belongs to the session, not to the registry
/// entries: an entry keeps its exposure, and the request builder declares the
/// entries this set names.
pub const Activation = struct {
    alloc: std.mem.Allocator,
    names: std.ArrayList([]const u8) = .empty,
    /// Bumped with every change, so a caller can tell whether the declared tool
    /// list has to be built again.
    gen: u64 = 0,

    pub fn init(alloc: std.mem.Allocator) Activation {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Activation) void {
        for (self.names.items) |name| self.alloc.free(name);
        self.names.deinit(self.alloc);
        self.names = .empty;
    }

    /// Whether the tool is activated.
    pub fn contains(self: *const Activation, name: []const u8) bool {
        for (self.names.items) |item| {
            if (std.mem.eql(u8, item, name)) return true;
        }
        return false;
    }

    /// The activated names, in the order they were activated.
    pub fn activated(self: *const Activation) []const []const u8 {
        return self.names.items;
    }

    /// Activates the tools. A name that is active already is kept once.
    pub fn activate(self: *Activation, names: []const []const u8) !void {
        for (names) |name| {
            if (self.contains(name)) continue;
            try self.names.append(self.alloc, try self.alloc.dupe(u8, name));
        }
        self.gen += 1;
    }

    /// The generation of the set. It changes with every activation.
    pub fn generation(self: *const Activation) u64 {
        return self.gen;
    }
};

/// Pi 1.4.0 `definition.exposure` (`mcp/tools.js`, `extensions/mcp/index.js:315`): how a registered
/// tool reaches the model.
///
/// Only `direct` tools are declared to the model. `codemode` and `deferred` tools are callable
/// from a script but never declared; they differ in the discovery tool the MCP extension
/// activates to reach them (`ensureDiscoveryActive`, `extensions/mcp/index.js:389-420`) and in
/// whether the `codemode` description lists them: Pi's `prepareCodemodeLoadout`
/// (`extensions/codemode/tool.js:209-241`) lists a tool by `loadout.getExposure`, keeps the ones
/// whose exposure is not `direct`, and suppresses only the `deferred` ones. `hidden` tools are
/// never registered.
pub const Exposure = enum { direct, codemode, deferred, hidden };

pub fn bind(
    comptime Kind: type,
    comptime Spec: type,
    comptime Call: type,
    comptime Event: type,
    comptime Result: type,
) type {
    comptime {
        if (!@hasField(Call, "kind")) {
            @compileError("registry call type must define `kind`");
        }

        const probe: Call = undefined;
        if (@TypeOf(probe.kind) != Kind) {
            @compileError("registry call.kind must match registry kind type");
        }
    }

    return struct {
        pub const Err = error{
            NotFound,
            KindMismatch,
        };

        pub const Sink = struct {
            vt: *const Vt,

            pub const Vt = struct {
                push: *const fn (self: *Sink, ev: Event) anyerror!void,
            };

            pub fn push(self: *Sink, ev: Event) !void {
                return self.vt.push(self, ev);
            }

            pub fn Bind(comptime T: type, comptime push_fn: fn (*T, Event) anyerror!void) type {
                return struct {
                    pub const vt = Vt{
                        .push = pushFn,
                    };
                    fn pushFn(s: *Sink, ev: Event) anyerror!void {
                        const self: *T = @fieldParentPtr("sink", s);
                        return push_fn(self, ev);
                    }
                };
            }
        };

        pub const Dispatch = struct {
            vt: *const Vt,

            pub const Vt = struct {
                run: *const fn (self: *Dispatch, call: Call, sink: *Sink) anyerror!Result,
            };

            pub fn run(self: *Dispatch, call: Call, sink: *Sink) !Result {
                return self.vt.run(self, call, sink);
            }

            pub fn Bind(comptime T: type, comptime run_fn: fn (*T, Call, *Sink) anyerror!Result) type {
                return struct {
                    pub const vt = Vt{
                        .run = runFn,
                    };
                    fn runFn(d: *Dispatch, call: Call, sink: *Sink) anyerror!Result {
                        const self: *T = @fieldParentPtr("dispatch", d);
                        return run_fn(self, call, sink);
                    }
                };
            }
        };

        pub const Entry = struct {
            name: []const u8,
            kind: Kind,
            spec: Spec,
            dispatch: *Dispatch,
            /// Pi `executionMode: "sequential"` (agent-loop.js:369-379): a batch holding any
            /// such tool runs one call at a time.
            sequential: bool = false,
            /// Pi 1.4.0 `definition.exposure` (`extensions/mcp/index.js:315` registers
            /// `getMcpToolExposure`'s four names unchanged): `.direct` tools are declared to the
            /// model; `.codemode` and `.deferred` are callable only through codemode/tool_search
            /// and are listed differently by the `codemode` description
            /// (`src/core/tools/codemode_loadout.zig`). Native pz entries are always `.direct`.
            exposure: Exposure = .direct,
            /// Pi 1.4.0 `_isActivatable` (`agent-session.js:1146-1155`): whether the tool may be
            /// declared to the model. An MCP tool the allowlist keeps only through the MCP
            /// exemption is registered (codemode and tool_search still reach it) but never
            /// declared. Native pz entries and every allow-listed tool are activatable.
            activatable: bool = true,
            /// Pi 1.4.0's `hiddenDeclarations` (`extensions/codemode/tool.js:216-240`): with
            /// `codemode.mode = "only"` and the codemode tool active, a request leaves this tool's
            /// declaration out while the tool stays registered and a script can still call it
            /// (CM-8, `src/core/tools/codemode_loadout.zig`). The exposure is the tool's own and
            /// does not change: the codemode description lists tools by exposure, not by what a
            /// request declares.
            hidden_declaration: bool = false,
            /// Pi's active set held this tool when the run started: `--tools` or `defaultTools`
            /// named it. Pi declares every active tool but a `hidden` one (`_applyToolLoadout`,
            /// `agent-session.js:1171-1177`), so a `deferred` tool the run names is declared from
            /// the first request on, as if `tool_search` had loaded it. The exposure stays the
            /// tool's own. Meaningless for a `direct` tool, which is declared anyway.
            active: bool = false,

            /// Whether the provider request declares this tool to the model.
            pub fn declared(self: Entry) bool {
                if (self.hidden_declaration or !self.activatable) return false;
                return self.exposure == .direct or (self.active and self.exposure != .hidden);
            }
        };

        pub const Registry = struct {
            entries: []const Entry,

            pub fn init(entries: []const Entry) Registry {
                return .{
                    .entries = entries,
                };
            }

            pub fn byName(self: Registry, name: []const u8) ?*const Entry {
                for (self.entries) |*entry| {
                    if (std.mem.eql(u8, entry.name, name)) return entry;
                }
                return null;
            }

            pub fn byKind(self: Registry, kind: Kind) ?*const Entry {
                for (self.entries) |*entry| {
                    if (entry.kind == kind) return entry;
                }
                return null;
            }

            pub fn run(
                self: Registry,
                name: []const u8,
                call: Call,
                sink: *Sink,
            ) (Err || anyerror)!Result {
                const entry = self.byName(name) orelse return Err.NotFound;
                if (call.kind != entry.kind) return Err.KindMismatch;
                return entry.dispatch.run(call, sink);
            }
        };
    };
}

const TKind = enum {
    read,
    write,
};

const TSpec = struct {
    timeout_ms: u32 = 0,
};

const TCall = struct {
    kind: TKind,
    value: i32,
};

const TEv = struct {
    id: u8,
};

const TResult = struct {
    code: i32,
};

const TReg = bind(TKind, TSpec, TCall, TEv, TResult);

test "registry lookup resolves by name and kind" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        read_is_read: bool,
        write_is_write: bool,
        write_name: []const u8,
        missing: bool,
    };
    const DispatchImpl = struct {
        dispatch: TReg.Dispatch = .{ .vt = &Bind.vt },
        fn run(_: *@This(), call: TCall, _: *TReg.Sink) !TResult {
            return .{ .code = call.value };
        }
        const Bind = TReg.Dispatch.Bind(@This(), run);
    };

    var read_impl = DispatchImpl{};
    var write_impl = DispatchImpl{};
    const entries = [_]TReg.Entry{
        .{
            .name = "read",
            .kind = .read,
            .spec = .{ .timeout_ms = 10 },
            .dispatch = &read_impl.dispatch,
        },
        .{
            .name = "write",
            .kind = .write,
            .spec = .{ .timeout_ms = 20 },
            .dispatch = &write_impl.dispatch,
        },
    };
    const reg = TReg.Registry.init(entries[0..]);

    const read = reg.byName("read") orelse return error.TestUnexpectedResult;
    const write = reg.byKind(.write) orelse return error.TestUnexpectedResult;

    try oh.snap(@src(),
        \\core.tools.registry.test.registry lookup resolves by name and kind.Snap
        \\  .read_is_read: bool = true
        \\  .write_is_write: bool = true
        \\  .write_name: []const u8
        \\    "write"
        \\  .missing: bool = true
    ).expectEqual(Snap{
        .read_is_read = read.kind == .read,
        .write_is_write = write.kind == .write,
        .write_name = write.name,
        .missing = reg.byName("missing") == null,
    });
}

test "registry run dispatches to named handler" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const SinkSnap = struct {
        ct: usize,
        last: u8,
    };
    const Snap = struct {
        res: TResult,
        missing: []const u8,
        mismatch: []const u8,
        read_ct: usize,
        write_ct: usize,
        sink: SinkSnap,
    };
    const SinkImpl = struct {
        sink: TReg.Sink = .{ .vt = &Bind.vt },
        ct: usize = 0,
        last: u8 = 0,

        fn push(self: *@This(), ev: TEv) !void {
            self.ct += 1;
            self.last = ev.id;
        }
        const Bind = TReg.Sink.Bind(@This(), push);
    };

    const DispatchImpl = struct {
        dispatch: TReg.Dispatch = .{ .vt = &Bind.vt },
        ct: usize = 0,
        add: i32,
        ev_id: u8,

        fn run(self: *@This(), call: TCall, sink: *TReg.Sink) !TResult {
            self.ct += 1;
            try sink.push(.{ .id = self.ev_id });
            return .{ .code = call.value + self.add };
        }
        const Bind = TReg.Dispatch.Bind(@This(), run);
    };

    var sink_impl = SinkImpl{};

    var read_impl = DispatchImpl{ .add = 10, .ev_id = 1 };
    var write_impl = DispatchImpl{ .add = 20, .ev_id = 2 };
    const entries = [_]TReg.Entry{
        .{
            .name = "read",
            .kind = .read,
            .spec = .{},
            .dispatch = &read_impl.dispatch,
        },
        .{
            .name = "write",
            .kind = .write,
            .spec = .{},
            .dispatch = &write_impl.dispatch,
        },
    };
    const reg = TReg.Registry.init(entries[0..]);

    const res = try reg.run("write", .{ .kind = .write, .value = 7 }, &sink_impl.sink);
    const missing = blk: {
        _ = reg.run("missing", .{ .kind = .read, .value = 1 }, &sink_impl.sink) catch |err| {
            if (err != TReg.Err.NotFound) return err;
            break :blk @errorName(err);
        };
        return error.TestUnexpectedResult;
    };
    const mismatch = blk: {
        _ = reg.run("read", .{ .kind = .write, .value = 1 }, &sink_impl.sink) catch |err| {
            if (err != TReg.Err.KindMismatch) return err;
            break :blk @errorName(err);
        };
        return error.TestUnexpectedResult;
    };
    const snap = Snap{
        .res = res,
        .missing = missing,
        .mismatch = mismatch,
        .read_ct = read_impl.ct,
        .write_ct = write_impl.ct,
        .sink = .{
            .ct = sink_impl.ct,
            .last = sink_impl.last,
        },
    };
    try oh.snap(@src(),
        \\core.tools.registry.test.registry run dispatches to named handler.Snap
        \\  .res: core.tools.registry.TResult
        \\    .code: i32 = 27
        \\  .missing: []const u8
        \\    "NotFound"
        \\  .mismatch: []const u8
        \\    "KindMismatch"
        \\  .read_ct: usize = 0
        \\  .write_ct: usize = 1
        \\  .sink: core.tools.registry.test.registry run dispatches to named handler.SinkSnap
        \\    .ct: usize = 1
        \\    .last: u8 = 2
    ).expectEqual(snap);
}
