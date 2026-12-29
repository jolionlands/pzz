PZZ-27 status (partial, handed in before the budget ran out).

What this branch is:

- Commit `5b00a67` carries open PR #62 over unchanged. Its tree hash is
  identical to PR #62's branch head `sv-1a2c1a8bc51-4e` / `6e54e0e`
  (`git rev-parse HEAD^{tree}` == `git rev-parse 6e54e0e^{tree}` ==
  `947f2c90ea4d5a8a756fa2cfa9d8241405271bbd`), so nothing in PR #62's work
  on `src/app/runtime.zig`, `src/core/policy.zig` and `src/tests.zig` was
  discarded or re-done.
- No second commit landed. The shared turn state extraction is NOT done.

What is left (the actual PZZ-27 deliverable):

Extract the turn state that `--mode rpc` and the future ACP mode both build
today out of `runRpc` into shared state, as its own commit, with no behavior
change. The duplication PR #62 introduced is at `src/app/runtime.zig`:
`runRpc` builds `cmd_cache`, `approval_bind`, `approval_loc`, `tctx`
(`TurnCtx`), `input` (`RpcInput`) and `turn` (`RpcTurn`) at roughly
lines 12145-12206, and `runAcp` rebuilds the same six at roughly
lines 13390-13460 with `events = null`.

Planned shape, which is mechanical and behaviour-preserving:

1. Add a file-scope `TurnState` in `src/app/runtime.zig` (not a new module:
   `TurnCtx` and `RpcTurn` live in `runtime.zig`, and moving them out would
   drag the whole `runtime.zig` helper web with it). Fields: `alloc`,
   `cmd_cache`, `approval_bind`, `approval_loc`, `input`, `tctx`, `turn`.
2. `fn init(self: *TurnState, spec: Spec) !void` fills it in the order
   `runRpc` already uses: `CmdCache.init`, `loadApprovalBindAlloc`,
   `getApprovalLocAlloc`, then `TurnCtx` (only `mode: *core.loop.ModeSink`,
   `pi_compaction` and `events` differ between the modes; everything else is
   the same expression in both), then `RpcInput` + `input.start()`, then
   `RpcTurn{ .catalog = if (native_route) |r| r.registry else null,
   .run_config = run_cmd }`.
3. `fn deinit(self: *TurnState) void` runs `turn.deinit()`, `input.deinit()`,
   `freeApprovalLoc`, `approval_bind.deinit`, `cmd_cache.deinit` — exactly
   the LIFO order the two `defer` chains already have, so cleanup is
   unchanged.
4. Build the struct in place (`var ts: TurnState = undefined`) because
   `tctx.cmd_cache`, `turn.input` and `turn.tctx` are pointers into it;
   then point `runRpc` and `runAcp` at `ts.turn`, `ts.tctx`, `ts.input`
   instead of their locals. `pending.bind`, `retry_wait`, `sink_impl` and
   `sink` stay with the RPC/ACP owners: they are mode state, not turn state.

Verification still owed before this can be reviewed as passing:

- `zig build -Dgit-hash=<hash> check` on the carried PR #62 baseline, and the
  same after the refactor.
- A filtered run for the RPC and ACP tests (`-Dtest-filter=rpc`,
  `-Dtest-filter=acp`) before and after, plus the full `zig build test`
  before install.
- The byte-identical RPC stdout proof (`--mode rpc` transcript captured
  before and after the move and compared with `cmp`).

No evidence is claimed for any of the above: the last `check`/`test` runs
started on this host but had not written a result before the run's turn
budget ended, so their outcomes are unverified here. No test files were
changed, and no ACP protocol method was added beyond PR #62's own.
