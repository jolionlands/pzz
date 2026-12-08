//! The `codemode` facade.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §3.4 lists the module layout.
//! `qjs.zig` is the hand-written binding to the vendored quickjs-ng engine that
//! `zig build` compiles (CM-1); `engine.zig` is the wrapper — limits, the
//! interrupt handler and the job queue (CM-2); `types.zig` is the shared spine
//! CM-3..CM-7 speak. `decl.zig`/`render.zig` (CM-3/CM-4) and the prelude's host
//! half and the executor (CM-5..CM-7) land on top of these.
//!
//! CM-5's host half, `bridge.zig`, is **not** re-exported here on purpose: this
//! facade is also the root module of the standalone `qjs-smoke` binary
//! (`build.zig:315-339`), and the bridge imports `src/core/tools.zig`, which that
//! module deliberately does not carry. Consumers in the main tree import it by
//! path (`core/codemode/bridge.zig`), as they already import `decl.zig`.

pub const qjs = @import("qjs.zig");
pub const engine = @import("engine.zig");
pub const types = @import("types.zig");
