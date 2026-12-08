# Development

## Building

pz needs **Zig 0.17.0**.

```powershell
zig build
```

The binary lands at `zig-out\bin\pz.exe` on Windows and
`zig-out/bin/pz` elsewhere.

```powershell
.\zig-out\bin\pz.exe --help
```

`zig` is not always on `PATH`. If it is not, call the compiler by its full
path.

## The build steps

| Step | What it does |
|---|---|
| `zig build` | Build the executable. The default step. |
| `zig build run` | Build and run pz. |
| `zig build test` | Run the unit tests. |
| `zig build check` | Compile the executable and the tests, without running them. |
| `zig build test-mcp` | Run the MCP client tests only. |
| `zig build test-eventloop` | Run the event-loop standalone harness. |
| `zig build perf` | Run the performance budget tests. |

## The dependencies

There are none, in the usual sense. `build.zig.zon` lists two vendored
packages, `ohsnap` and `zcheck`, and both live in `vendor/` in this
repository:

```json
.dependencies = .{
    .ohsnap = .{ .path = "vendor/ohsnap" },
    .zcheck = .{ .path = "vendor/zcheck" },
},
```

`ohsnap` is the snapshot-testing helper the tests use. `zcheck` is the
property-testing helper.

There is no runtime dependency: pz does not use Node.js, Python, a package
manager, or an embedded script engine. The executable is self-contained.

## The layout

```text
src/
  app/          the command line, the settings, the runtime, the subcommands
  core/         the agent loop, the providers, the tools, the session, the MCP client
  modes/        the TUI, the print mode, the shared mode plumbing
  perf/         the performance budget tests
  test/         the harnesses and the integration tests
  iog.zig       the I/O shim over std.Io
  env.zig       the cross-platform environment lookup
vendor/        the two vendored test helpers
tools/wf/      the workflow checkers
```

The rule of thumb: `core` has no dependency on `app`, and `app` has no
dependency on `modes`. The `modes` layer talks to `core` through the mode
sink.

## The tests

```powershell
zig build test
```

The tests are in the source files themselves, next to the code they cover,
and in `src/test/` for the integration ones.

Some tests need a PTY and only run on POSIX. Some need a network and are
skipped when the environment does not provide one. A test that needs a
credential skips itself when the credential is not set.

## The rules

The house rules are in `AGENTS.md` at the root of the repository. The short
version:

- Correctness over speed.
- No silent fallbacks: an error must surface.
- Hard cutovers only: no compatibility shims.
- Root-cause fixes only.
- Find the anchor with `rg -n`, then read a window around it.

## The checkers

The workflow checkers live in `tools/wf/`. They are ordinary scripts and they
run against the built binary.

## Before you push

```powershell
zig build check
zig build test
```

`zig build check` compiles everything without running it, which is the fast
gate. `zig build test` is the slow one; run it once, not in a loop.
