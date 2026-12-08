//! One atomic canonical append for a Plan state and its optional completion.
const session = @import("../session.zig");

pub const Publisher = struct {
    store: *session.SessionStore,
    sid: []const u8,
    at_ms: i64,

    pub fn save(self: Publisher, data_json: []const u8, completed: bool) !void {
        const records = [_]session.Event.Custom{
            .{ .custom_type = "pi-plan", .data_json = data_json },
            .{ .custom_type = "pi-plan-complete", .data_json = "\"**Plan Complete!**\"", .message = true, .display = true },
        };
        try self.store.append(self.sid, .{ .at_ms = self.at_ms, .custom = records[0 .. if (completed) @as(usize, 2) else 1] });
    }
};
