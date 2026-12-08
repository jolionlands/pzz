//! Scoped X0a test root: components only, no runtime/provider imports.
comptime {
    _ = @import("ext.zig");
    _ = @import("host_test.zig");
    _ = @import("oracle_test.zig");
    _ = @import("ports/laguna_test.zig");
}
