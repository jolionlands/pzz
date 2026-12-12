//! Pi 1.4.0 uses separate pending queues for steering and follow-up.
const std = @import("std");
const Value = std.json.Value;

pub const Mode = enum {
    one_at_a_time,
    all,

    /// PendingMessageQueue.peek() batches only the exact string "all".
    pub fn parse(text: []const u8) Mode {
        return if (std.mem.eql(u8, text, "all")) .all else .one_at_a_time;
    }

    pub fn fromJson(value: Value) Mode {
        return if (value == .string) parse(value.string) else .one_at_a_time;
    }

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .one_at_a_time => "one-at-a-time",
            .all => "all",
        };
    }
};

pub const Modes = struct {
    steering: Mode = .one_at_a_time,
    follow_up: Mode = .one_at_a_time,

    /// Missing keys inherit the lower layer. Explicit null resets that queue.
    pub fn resolve(profile: Modes, global: ?Value, project: ?Value) Modes {
        var result = profile;
        for ([_]?Value{ global, project }) |layer| {
            const settings = layer orelse continue;
            if (settings != .object) continue;
            if (settings.object.get("steeringMode")) |v| result.steering = Mode.fromJson(v);
            if (settings.object.get("followUpMode")) |v| result.follow_up = Mode.fromJson(v);
        }
        return result;
    }
};
