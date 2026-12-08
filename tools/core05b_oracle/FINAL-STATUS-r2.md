# Round2 final status — partial delivery

**Historical status at Round2 handoff.** [ROUND3.md](ROUND3.md) supersedes the
uncommitted-filesystem warning and partial ACE decoder below. Those files are
now integrated; Unicode/ACE URL authorities have an explicit named refusal.
Windows runtime and product-capture qualification remain pending.

Branch: `hub/sa-f7ad1-6bbd4`. Review base:
`84de1d51b04e151685e026a9dfc6be1462ce5f5f`.

## Committed changes

- 01–04: process ownership, bounded bridge lifetime, live cancellation/drain,
  full DWORD status. See process-r2.md for source anchors, test names and counts.
- 06: tilde, URL path parsing and ordered read variants; final follow-up fixes
  encoded pipe drive rejection and IPv6/numeric/ACE host conversion. Added
  `file_url_host.zig` (~90 lines), two behavioral URL regressions and an
  all-allocation-failures witness in `file_url.zig`. Reuses the existing checked
  WHATWG ASCII/IP host parser with owned arena cleanup. ACE authority input is
  bounded to 4096 bytes to bound insertion work.
- 07 and home ruling: both production dispatch boundaries preserve Pi literal
  cwd; personal skills use HOME || homedir, package/tool tilde uses homedir.
  Existing combined CLI HOME expectation was replaced with three independent
  fixtures because its personal-skills expectation contradicted Pi.

## NOT completed / NOT acceptance claims

- 05/08/09: filesystem lane did not finish integration before handoff. Its dirty
  `path_guard_win.zig`, `path_guard.zig` and `core05b_test.zig` are NOT part of the
  final parent commit. At the last check, `path_guard_win.zig:242,266` referenced
  undefined `RetainedWalk`; `c05b-r2-green-shell-integrated` was a compile failure,
  with no tests executed. Do not merge those unfinished worktree edits.
- 06 is not complete WHATWG/IDNA parity: `file_url_host.zig:normalize` shares the
  parser's explicit lack of UTS #46 non-ASCII authority mapping. Node accepts
  `file://BÜCHER/share/a`; this implementation refuses it. Complete Unicode IDNA
  validation is also not established by the sampled ACE vectors. The independent
  `url-host-r2.mjs` records the exact pinned-Node result; no literal fallback.
- No Windows runtime execution was possible. Windows RED candidates and GREEN
  emits are unexecuted, not passed. Final URL host follow-up has native checks;
  its Windows emits remain for the lead.
- Exact EOF-break interleaving is not proven by the current actual-loop witness;
  see process-r2.md. Multi-volume qualification and product EQUAL captures remain
  outstanding as listed in ROUND2.md.

## Evidence and exact Windows handoff

All RED/GREEN labels and pass/fail/skip counts, including compile/setup failures,
are in runs-r2.md; detailed behavioral reasons are in process-r2.md, paths-r2.md
and home-cwd-r2.md. URL follow-up RED: c05b-r2-red-url-host-isolated, 1/2/0;
its expected-error fixture leaked the unexpected successful return only during
RED, and was corrected to free it. Final GREEN label:
`c05b-r2-green-url-host-final` (see receipt inventory for executed counts).
Pinned Node urls-r2.mjs now covers 25 vectors. home-r2.mjs: 3/0; paths-r2.mjs
--oracle: PASS (macOS normalization-insensitive witnesses explicitly identified).

Lead must execute BOTH Windows ARM64 and x64. Exact roots and filters are in
ROUND2.md's Windows table (including native controls). In particular run
`src/core/tools/file_url.zig`, filter `c05b-r2-paths WHATWG`, after the host
follow-up. Filesystem roots in that table are still pending implementation,
not a claim that their current dirty source compiles. Retain the real native
CTRL_BREAK helper requirement; never fabricate a helper path.
