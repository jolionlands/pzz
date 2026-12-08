//! 0.17: `Io.File.Stat` exposes `permissions`, not `mode`. POSIX hosts carry a
//! Permissions struct with toMode(); Windows carries an enum. Both become u32 bits.
pub fn of(stat: anytype) u32 {
    const P = @TypeOf(stat.permissions);
    return switch (@typeInfo(P)) {
        .@"enum" => @intCast(@intFromEnum(stat.permissions)),
        else => @intCast(stat.permissions.toMode()),
    };
}
