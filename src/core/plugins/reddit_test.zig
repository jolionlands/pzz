//! P12's platform-independent test root. No host/runtime or HTTP imports.
comptime {
    _ = @import("../jsjson_test.zig");
    _ = @import("common/text_test.zig");
    _ = @import("reddit/request_test.zig");
    _ = @import("reddit/render_test.zig");
    _ = @import("oracle_test.zig");
}
