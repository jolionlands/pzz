//! Module facade for the agent core.
//!
//! The harnesses need to build `core/agent.zig` on its own, but that module root lives in
//! `src/core/`, where files cannot reach the shared test helpers in `src/test/` or `src/env.zig`.
//! Rooting the module here widens the root to `src/` while keeping the same code.
pub const agent = @import("core/agent.zig");
