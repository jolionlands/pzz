//! Targeted test root for slice w5-net-r2. It compiles and runs only the wave-5
//! net tests (win_poll, oauth_callback, event_loop) so 245 does not need the
//! full `zig build test`. Run it with tools\wf\w5net-tests.cmd.
const std = @import("std");

// refAllDecls analyzes each namespace, so its test blocks are discovered.
// A bare `_ = @import(...)` left event_loop.zig unanalyzed (iog declared but unused).
test {
    std.testing.refAllDecls(@import("../../src/core/win_poll.zig"));
    std.testing.refAllDecls(@import("../../src/core/providers/oauth_callback.zig"));
    std.testing.refAllDecls(@import("../../src/core/event_loop.zig"));
}
