//! Absolute fixture paths that stay valid on every host the suite runs on.
const builtin = @import("builtin");

pub const root = if (builtin.os.tag == .windows) "C:/synthetic" else "/synthetic";
