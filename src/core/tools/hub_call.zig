//! Native workflow validation and admission before the existing MCP transport.
const std = @import("std");
const hubnames = @import("../names.zig");
const iog = @import("iog");
const tools = @import("../tools.zig");
const manager = @import("../mcp/manager.zig");
const contracts = @import("hub_tool.zig");
const workflow = @import("../hub/workflow.zig");
const rich = @import("../hub/result.zig");
const generic = @import("mcp_tool.zig");
const pi = @import("hub_pi.zig");

/// Native runtime authority. An object it returns changed is validated against the
/// schema again before use; one it returns unchanged keeps the caller's check.
pub const Admission = struct {
    /// Caller-owned state must remain stable until Handler.run returns.
    context: ?*anyopaque,
    admit: *const fn (?*anyopaque, std.mem.Allocator, []const u8, std.json.Value) anyerror!std.json.Value,
};

pub const Handler = struct {
    alloc: std.mem.Allocator,
    mgr: *manager.Manager,
    /// Context slices are borrowed for synchronous run; the runtime owns the snapshot.
    context: ?contracts.Context = null,
    base_timeout_ms: u32 = 2000,
    admission: ?Admission = null,
    max_bytes: usize = 256 * 1024,
    /// Overrides only workflow entropy; transport and other I/O keep their existing owner.
    entropy_io: ?std.Io = null,

    /// Pi's order for a model call: validate and coerce the arguments, run the `execute` pre-checks,
    /// and only then act. A Pi failure is returned as a failed tool result whose model-visible text is
    /// the installed message, with no admission, gate, secret or wire effect. Missing authority or
    /// context fails exactly as `run` does, before any argument is examined. Passing arguments are
    /// forwarded in their validated, coerced form.
    pub fn runChecked(self: Handler, call: tools.Call, sink: *tools.Sink) anyerror!tools.Result {
        if (call.kind != .mcp or std.meta.activeTag(call.args) != .mcp) return error.KindMismatch;
        const args = call.args.mcp;
        if (self.admission == null or self.context == null or !hubnames.isHub(args.server) or
            workflow.fromRemote(args.tool) == null) return self.run(call, sink);
        if (call.cancel) |source| if (source.isCanceled()) return error.Canceled;
        var checked = try pi.check(self.alloc, args.tool, args.args_json);
        defer checked.deinit();
        switch (checked.result) {
            .message => |text| {
                const slice = tools.truncate.apply(text, self.max_bytes);
                var result = try tools.shared.buildSlicedResult(self.alloc, call.id, call.at_ms, slice);
                // The loop shows a failed result by its message, so the message aliases the owned chunk.
                result.final = .{ .failed = .{ .kind = .invalid_args, .msg = result.out[0].chunk } };
                return result;
            },
            .args => |json| {
                var forwarded = call;
                forwarded.args = .{ .mcp = .{ .server = args.server, .tool = args.tool, .args_json = json } };
                return self.runWith(forwarded, sink, .pi_checked);
            },
        }
    }

    pub fn run(self: Handler, call: tools.Call, sink: *tools.Sink) anyerror!tools.Result {
        return self.runWith(call, sink, .schema);
    }

    fn runWith(self: Handler, call: tools.Call, sink: *tools.Sink, check: contracts.Check) anyerror!tools.Result {
        _ = sink;
        if (call.kind != .mcp or std.meta.activeTag(call.args) != .mcp) return error.KindMismatch;
        if (call.cancel) |source| if (source.isCanceled()) return error.Canceled;
        const args = call.args.mcp;
        if (!hubnames.isHub(args.server)) return error.HubPreparedRouteRequired;
        const name = workflow.fromRemote(args.tool) orelse return error.UnknownTool;
        const server = self.mgr.findServer(hubnames.real("hub")) orelse return error.HubPreparedRouteRequired;
        switch (server.conn orelse return error.HubPreparedRouteRequired) {
            .http => |http| if (http.prepared_hub == null or !http.workflow_route)
                return error.HubPreparedRouteRequired,
            .stdio => return error.HubPreparedRouteRequired,
        }
        const admission = self.admission orelse return error.HubAdmissionRequired;
        var context = self.context orelse return error.HubContextRequired;
        if (context.cwd.len == 0 or context.session_id.len == 0 or
            !std.unicode.utf8ValidateSlice(context.cwd) or !std.unicode.utf8ValidateSlice(context.session_id))
            return error.HubContextRequired;
        // Correlation belongs to this native invocation, never a model argument.
        context.tool_call_id = call.id;
        var prepared = try contracts.prepareWith(self.alloc, args.tool, args.args_json, context, self.base_timeout_ms, check);
        defer prepared.deinit();
        const arena = prepared.arena.allocator();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, prepared.args_json,
            .{ .allocate = .alloc_always, .parse_numbers = false });
        const admitted = try admission.admit(admission.context, arena, args.tool, parsed);
        if (admitted != .object or !rich.bounded(admitted, 0)) return error.InvalidArguments;
        const encoded = try std.json.Stringify.valueAlloc(arena, admitted, .{});
        // Dispatch the returned object, rather than the original request. Pi-checked
        // arguments returned unchanged skip the schema re-check; anything the admission
        // changed is validated by the schema again.
        const recheck: contracts.Check = if (std.mem.eql(u8, encoded, prepared.args_json)) check else .schema;
        var narrowed = try contracts.prepareWith(self.alloc, args.tool, encoded, context, self.base_timeout_ms, recheck);
        defer narrowed.deinit();
        if (call.cancel) |source| if (source.isCanceled()) return error.Canceled;
        // Each admitted invocation owns a fresh workflow ID, separate from model/session IDs.
        var entropy: [16]u8 = undefined;
        try (self.entropy_io orelse iog.get()).randomSecure(&entropy);
        entropy[6] = (entropy[6] & 0x0f) | 0x40;
        entropy[8] = (entropy[8] & 0x3f) | 0x80;
        const hex = std.fmt.bytesToHex(entropy, .lower);
        var request_id: [36]u8 = undefined;
        @memcpy(request_id[0..8], hex[0..8]);
        request_id[8] = '-';
        @memcpy(request_id[9..13], hex[8..12]);
        request_id[13] = '-';
        @memcpy(request_id[14..18], hex[12..16]);
        request_id[18] = '-';
        @memcpy(request_id[19..23], hex[16..20]);
        request_id[23] = '-';
        @memcpy(request_id[24..36], hex[20..32]);
        var outcome = try self.mgr.callTool(self.alloc, hubnames.real("hub"), narrowed.remote_name, narrowed.args_json,
            .{ .cancel = call.cancel, .timeout_ms = narrowed.timeout_ms, .request_id = &request_id, .call_id = call.id });
        switch (outcome) {
            .ran => |raw| {
                // Classify using the complete response before the shared text limit.
                const adapted = rich.adapt(self.alloc, name, .{
                    .is_error = raw.is_error, .text = raw.text,
                    .content_json = raw.content_json, .details_json = raw.details_json,
                }, std.math.maxInt(usize)) catch |err| {
                    raw.deinit(self.alloc);
                    return err;
                };
                raw.deinit(self.alloc);
                outcome = .{ .ran = .{ .text = adapted.text, .details_json = adapted.details_json,
                    .is_error = adapted.is_error } };
            },
            .refused => {},
        }
        return (generic.Handler.init(.{ .alloc = self.alloc, .mgr = self.mgr,
            .max_bytes = self.max_bytes, .now_ms = call.at_ms })).finish(call, .{ .server = hubnames.real("hub"), .tool = narrowed.remote_name }, outcome);
    }
};
