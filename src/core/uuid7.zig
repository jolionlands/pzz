//! Time-ordered UUIDv7, the way pi 1.4.0 makes a session id.
//!
//! pi's `createSessionId()` is `uuidv7()` from
//! `.pi-ref/1.4.0/pi-ai/dist/utils/uuid.js`. The first 48 bits are the
//! millisecond timestamp, then 4 bits of version, 41 bits of a sequence the
//! generator hands out in order, 2 bits of variant and 62 random bits.
//!
//! A session id is the visible half of a session file name: the file is
//! `<timestamp>_<session-id>.jsonl`, so two sessions of the same millisecond
//! differ by the rest of the uuid.
const std = @import("std");
const iog = @import("iog");

/// The largest timestamp a 48-bit field holds.
pub const max_timestamp_ms: i64 = 0xff_ff_ff_ff_ff_ff;

/// The largest value of the 41-bit sequence.
const max_sequence: u64 = (@as(u64, 1) << 41) - 1;

/// The last sequence the generator handed out, or null before the first.
///
/// pi keeps the counter across calls so that two ids made in the same
/// millisecond still sort in the order they were made.
var sequence: ?u64 = null;
var sequence_lock: std.Io.Mutex = .init;

/// A fresh UUIDv7 for this millisecond, as 36 lowercase hex characters.
///
/// The text is `xxxxxxxx-xxxx-7xxx-yxxx-xxxxxxxxxxxx`: the version nibble is
/// 7, the variant nibble is 8, 9, a or b.
pub fn uuidv7Alloc(alloc: std.mem.Allocator, timestamp_ms: i64) ![]u8 {
    var buf: [36]u8 = undefined;
    uuidv7Into(&buf, timestamp_ms);
    return alloc.dupe(u8, &buf);
}

/// Write a UUIDv7 for this millisecond into a 36-byte buffer.
pub fn uuidv7Into(out: *[36]u8, timestamp_ms: i64) void {
    var entropy: [16]u8 = undefined;
    iog.randomBytes(&entropy);
    encode(out, timestamp_ms, entropy, advanceSequence(entropy));
}

/// The sequence this call uses: pi takes the first one from the entropy and
/// counts up from there.
fn advanceSequence(entropy: [16]u8) u64 {
    sequence_lock.lockUncancelable(iog.get());
    defer sequence_lock.unlock(iog.get());
    if (sequence) |value| {
        // pi throws on exhaustion; a session id that cannot be made is no
        // reason to stop a run, so the counter wraps instead.
        sequence = if (value >= max_sequence) 0 else value + 1;
    } else {
        sequence = (@as(u64, entropy[1]) << 32) |
            (@as(u64, entropy[2]) << 24) |
            (@as(u64, entropy[3]) << 16) |
            (@as(u64, entropy[4]) << 8) |
            @as(u64, entropy[5]);
    }
    return sequence.?;
}

/// Lay a UUIDv7 out: the 48-bit timestamp, the version, the 41-bit sequence,
/// the variant, and the remaining entropy bits, in pi's byte order.
pub fn encode(out: *[36]u8, timestamp_ms: i64, entropy: [16]u8, seq: u64) void {
    std.debug.assert(timestamp_ms >= 0 and timestamp_ms <= max_timestamp_ms);

    var bytes = entropy;
    const stamp: u64 = @intCast(timestamp_ms);
    for (0..6) |index| {
        const shift: u6 = @intCast((5 - index) * 8);
        bytes[index] = @truncate(stamp >> shift);
    }
    bytes[6] = 0x70 | @as(u8, @truncate((seq >> 37) & 0x0f));
    bytes[7] = @truncate((seq >> 29) & 0xff);
    bytes[8] = 0x80 | @as(u8, @truncate((seq >> 23) & 0x3f));
    bytes[9] = @truncate((seq >> 15) & 0xff);
    bytes[10] = @truncate((seq >> 7) & 0xff);
    bytes[11] = @as(u8, @truncate((seq & 0x7f) << 1)) | (bytes[11] & 0x01);

    const hex = "0123456789abcdef";
    var at: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (index == 4 or index == 6 or index == 8 or index == 10) {
            out[at] = '-';
            at += 1;
        }
        out[at] = hex[byte >> 4];
        out[at + 1] = hex[byte & 0x0f];
        at += 2;
    }
    std.debug.assert(at == 36);
}

test "P41 uuidv7 carries the timestamp, the version and the variant" {
    var entropy: [16]u8 = undefined;
    for (&entropy, 0..) |*slot, index| slot.* = @intCast(index + 1);

    var out: [36]u8 = undefined;
    encode(&out, 1_760_000_000_000, entropy, 0x1_0000_0000);

    // 1760000000000 ms since the epoch, big-endian in the first six bytes.
    try std.testing.expectEqualStrings("0199", out[0..4]);
    // The version nibble is 7 and the variant nibble is one of 8..b.
    try std.testing.expectEqual(@as(u8, '7'), out[14]);
    try std.testing.expectEqual(@as(u8, '-'), out[8]);
    try std.testing.expectEqual(@as(u8, '-'), out[13]);
    try std.testing.expectEqual(@as(u8, '-'), out[18]);
    try std.testing.expectEqual(@as(u8, '-'), out[23]);
    const variant = out[19];
    try std.testing.expect(variant == '8' or variant == '9' or variant == 'a' or variant == 'b');
    for (out) |ch| {
        try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f') or ch == '-');
    }
}

test "P41 uuidv7 ids of one millisecond sort by their sequence" {
    var entropy: [16]u8 = undefined;
    for (&entropy, 0..) |*slot, index| slot.* = @intCast(index + 1);

    var first: [36]u8 = undefined;
    encode(&first, 1_760_000_000_000, entropy, 0x1_0000_0000);
    var second: [36]u8 = undefined;
    encode(&second, 1_760_000_000_000, entropy, 0x1_0000_0001);

    // The same millisecond and the same entropy: only the sequence moves, so
    // the later id sorts after the earlier one.
    try std.testing.expect(std.mem.order(u8, &first, &second) == .lt);
}
