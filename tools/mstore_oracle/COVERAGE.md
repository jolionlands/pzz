# Behavioral map against P05/P13 brief section 5.2

The plan gives group totals, not a canonical list of individual case IDs. This
map names concrete selectors in the emitted `cases` arrays and the corresponding
generation code in `lib/groups/`. It does not designate an arbitrary first N
cases as required or discard extra observations to match arithmetic.

| Group | Plan / actual | Concrete behavior and evidence |
|---|---|---|
| M1 | 8 / 8 | `M1-remote-config-*` covers file, directory, absent, empty env and default present/absent; every permutation captures the tool surface. `M1-schema-vs-pz-argument-corpus` compares the exact schema. |
| M2 | 340 / 340 | Every parameter set runs in `*-local` and `*-shared` modes, recording real fixture argv. Minimal/all/optional/empty, silo/dir combinations, undeclared consolidate values, JS numeric edges and empty context are generated in `parameterSets()`. Numeric IDs retain an index because -0/0 and 2^53/+1 stringify equally. JSON input alone cannot preserve -0; the source and indexed identity preserve that provenance. |
| M4 | 22 / 35 | `recall-*`, `store-*`, `link-*`, `walk-*`, `invalidate-*`, `set_status-*`, `alias_add-*`, `alias_find-*`, and `unknown-action` cover every source error message and returned-error shape. `store-content-empty-string-is-allowed` plus new `*-zero-is-allowed` cases distinguish falsy from null. All 30 recovered cases remain; five new zero ID/from/to cases strengthen the named edge. Count above plan: 13. |
| M6 | 140 / 170 | `results-empty/one/three`, `results-score-*` (0.0625, 1e21, negative), `results-id-*` (every JSON type), missing fields, `walk-one/three/missing-depth/negative-depth`, `nodes-array`, `id-number`, affected/dir/nodes/edges, scalars, padded/BOM/invalid UTF-8, and `stdout-cap-*` cover the brief. The retained `extra-*` corpus extends result arities, score/id/topic/content types, Unicode, malformed walk containers, padding, invalid bytes and cap/chunk boundaries. It contains 120 additional cases relative to the original 50-case seed; all 170 remain, 30 above the plan. Duplicate seed/extra labels were made distinct. |
| S1 | 4 / 4 | Schema/corpus, exact description/label, real load-time fixture invocation and registration surface. Factory child close is awaited before reading its log. |
| S2 | 40 / 40 | `pid-*` covers missing/empty/whitespace/CRLF, sign/zero, decimal prefix parsing, hex/exponent/fraction/20 digits/int32 bounds, BOM/NUL, invalid UTF-8, 1 MiB files and directory-as-file. `pid-infinity` adds non-finite spelling to the recovered 39. |
| S3 | 12 / 12 | `self`, `parent`, `live-child`, `exited-child`, never-used, system 1/2/4, zero/negative and overflow probes. System permission results are macOS observations; this is not evidence of Windows System/protected-process behavior. |
| S4 | 40 / 40 | Ten home spellings x missing/live/stale/empty PID states. Relative, lowercase-drive and UNC-looking spellings are inside sandbox cwd. Backslashes are POSIX filename characters here. Native Win32 join behavior remains unqualified. |
| S5 | 20 / 20 | `alive-pid-no-spawn`, `stale-pid-spawns`, missing PID, missing/directory/non-executable binary, blocked PID directory, unset/empty/absolute/extension/bare PATH forms, and PID rewrite. Seven added parse-to-lifecycle cases cover empty/whitespace/nonnumeric/zero/negative/overflow and a live numeric prefix with suffix. Spawn observations contain detached=true, stdio=ignore, shell=false, windowsHide=true, and on:error before unref. No claim that the short-lived fake daemon outlives Pi. |
| S6 | 26 / 26 | Exit 0/1/2/127/255; empty/whitespace/multiline/Unicode stdout; stderr alone and both streams; successful trim versus failure raw text; no-output placeholders; ENOENT; ready-barrier abort and partial output. Twelve added cases cover raw whitespace, empty error streams, single error stream, BOM/NBSP and CRLF trim, NUL, invalid bytes, JSON retained as text, delayed ASCII chunks and Unicode errors. |
| S7 | 6 / 6 | Same URL cache, new generation, frozen constants, registration throw, daemon-load safety and spawn-before-register timeline. These are direct module/factory experiments. The brief's two real `DefaultResourceLoader.reload()` cycles and session replacement are NOT driven; this acceptance criterion remains open despite the matching count. |
| S8 | 8 / 15 | Eight sleep_time render cases: status/kick/missing call, success/error/empty/nontext/expanded-long result. Each records input result, component tree and real pi-tui lines at widths 80/120. Seven retained memory render samples are extras and do not close M10. |
| H | 14 / 14 | Exact `H-*` IDs cover returned failure with/without details stored as non-error; thrown failure plus empty details; validation text/flag; missing tool text/flag; parallel starts plus stored source order; abort before execution (text/no invocation) and during a real fixture child; promptSnippet absence. Uses installed agent-loop and system-prompt code with stub model stream. |

Implemented group total: plan 680, actual 730. The difference is M4 +13, M6 +30,
S8 +7. A count threshold catches truncation, not semantic completeness. The
static verifier pins selected distinctions, and `--check` detects any changed
captured behavior against the checked-in references.

Future groups: M3 --dir model-input quirk; M5 branch auto_context and UTF-16
cuts; M7 full process failures; M8 memory cancellation; M9 executable resolution
including Windows PATHEXT/cwd lookup; M10 complete memory rendering; optional P
real Python client against a fake service. Additional open work: S7 real loader
lifecycle; common Zig fixture; native replay, request diffs, ARM64/x64 product
runs and UI keyboard tests. Live service output, model-backed Mstore behavior and
real daemon locking are outside this offline package.
