# Memory and worker checks

## Reproduce the comparison

Use Linux with procfs and Python 3.11 or later. Build both binaries with
the same Zig 0.17.0 toolchain, target and optimization mode. Run from a
clean checkout. The paths below point to executables, except for the Pi
JavaScript entry point.

```sh
zig build -Doptimize=ReleaseSafe -Dgit-hash="$(git rev-parse --short=12 HEAD)"
python3 tools/ux/ram.py --pz zig-out/bin/pz --before "$BASELINE" \
  --node "$NODE" --pi "$PI_JS" --codex "$CODEX" --runs 5 > short.jsonl
python3 tools/ux/ram.py --pz zig-out/bin/pz --before "$BASELINE" \
  --mode saved --turns 34 --runs 3 > saved.jsonl
zig build test-pty -Dtest-filter=MEM-PTY --summary all
```

The comparison programs are optional. Use the native Codex executable.
The script creates temporary profiles and a local HTTP server. It uses a
synthetic key and messages. Each sample starts a new process tree. Inspect
the exit status and row count before computing medians. A partial output
file does not establish that all the clients completed the workload.

* `CLI` measures a single prompt while the first response is held. The
  timer runs from process launch until receipt of the request body.
* `TUI` uses a 112 by 36 terminal. The first idle sample is at least three
  seconds after launch. For Codex the runner also waits for the configured
  model in the workspace. Each turn records the pending request, milliseconds from
  Enter to the request, memory after the answer and request length.
  Saving is off for the short Pi and pz runs. Codex uses `--no-daemon`
  with plugins disabled in the temporary profile and may make an extra
  request. Git is restricted to local files for the benchmark processes.
  This setup excludes plugin catalog installation from the comparison.
* `tall` sends a single 4,097-line answer and tests resize and a fresh
  conversation. `async` starts three background workers with a local
  package fixture, checks that all three requests arrived, then checks
  that the inspector exposes all three distinct answers.
* `saved` exercises pz session replay. Each response contains 30 reasoning
  deltas and 120 answer deltas including a unique final marker. The runner
  requires each marker on disk before taking its post-turn sample. It fails
  after ten seconds if a reply is missing. The large-output and worker workloads
  and the saved workload only run against pz binaries.

Memory vectors contain tree RSS in MiB, tree PSS in MiB, process count and
root RSS in MiB. For comparisons use the median of the second element.
Linux PSS divides shared pages between users of each page. Adding RSS
counts the code shared by several children repeatedly. Sampled memory is
not a high-water mark. The HTTP server is outside the measured tree.
Use the CLI and TUI times to check client overhead only. A shared host,
filesystem cache, model format and different built-in tools all affect them.

## Clean profile check

With Codex 0.177.4 on Linux x86-64, leaving plugin discovery enabled
started a background Git clone in the fresh profile. One run failed during
cleanup. Blocking network Git alone still left startup work in the sample.
To check a fixture change, run both the CLI and TUI modes three times
with the native Codex binary. Require all six rows, a clean exit and no
plugin clone in the temporary directory. In the 2026-12-16 check each
interactive run made six local requests for five prompts. Median Codex
PSS after the fifth answer was 196 MiB with plugins disabled. This is a
clean-profile comparison. An existing installation can load more services.

## Regression coverage

The separate `MEM-PTY` test drives 34 turns of the real program, waits
for the last reply, verifies it in the saved JSONL file and requires a
clean exit. Its sampled process is the chat client. Linux reads anonymous
resident memory plus swap. ConPTY reads committed private bytes from the
Windows process handle. Compare growth within each OS. Those counters
are different from the whole-tree PSS figures in the benchmark.

Keep the input reader draining while the child streams. An early run
stalled after 20 turns because each read searched every earlier frame.
The regression test now exercises every split of the answer marker.
The inspector tests cover selection, independent scrolling, stopping
while editing, a timed-out worker, a hidden draft after resize and a
live answer that excludes reasoning. Model checks for the child inbox
and thread dispatch visited 20,322 and 125 distinct states respectively.

## Saved session checks

The old Linux limit allowed 32 MiB of growth. The regression test now
requires less than 10 MiB of growth between turns 4 and 34. It waits for
streaming and finishing indicators to clear. On Windows the limit remains
64 MiB of private commit. The 34-turn workload has a three-minute ConPTY
watchdog. The per-step and application deadlines are unchanged.

The filesystem store uses pages for the file, decoded model document and
projected events. Their release points are separate. The reader must still
return intact messages after the document is gone. The display path keeps
its own shortening behavior. The B6-F4 tests check these lifetimes.

A single Linux Debug run of the updated test measured 7,036 KiB at
turn 4 and 7,876 KiB at turn 34. All 87 focused tests passed.
The workload used Zig 0.17.0, a local SSE server and a fresh profile.
These two samples measure anonymous resident memory plus swap. They
exclude shared code and do not measure peak usage while loading the file.

## 2026-12-16 initial check

Zig 0.17.0 on Linux x86-64, Debug, fresh profile, local SSE and 34
saved turns. The following are single-run regression samples from the
same workload. Scheduling and allocator page reuse can move the numbers.
Use the repeated ReleaseSafe measurements when comparing clients.

| Run allocator | At turn 4 (KiB) | At turn 34 (KiB) | Growth (KiB) |
| --- | ---: | ---: | ---: |
| Freeing allocator with per-thread lists | 10,080 | 62,080 | 52,000 |
| C allocator | 8,352 | 22,464 | 14,112 |

The initial limit after turn 4 was 32 MiB on Linux and 64 MiB on Windows.
The test does not establish a universal cap on application memory. Large tool
results, additional workers, loaded extensions and longer histories change
the workload.

The combined focused run passed 424 of 440 tests with 16 skips. A filter
with no matches ran four tests. The two previously failing narrow-view
checks also passed in a separate 28-test rerun.

The first POSIX spawn regression failed with one extra descriptor.
An explicit close-on-exec error stream fixed it. The isolated check passed
5/5 including the four harness tests.

## Allocator comparison

Three runs per setting on the same Linux x86-64 host with 32 logical
CPUs and Zig 0.17.0 ReleaseSafe. The two builds used the same source
snapshot (Git src tree `c8c21073152f`) apart from the allocator passed to
`runCommand`. Each saved session made 34 requests, included the final
answer and measured 441,161 bytes. The numbers below are medians in MiB
of process-tree PSS. These runs isolate the allocator choice before the
last compact-header and descriptor changes.

| Workload | Zig SMP | C allocator |
| --- | ---: | ---: |
| Idle terminal | 9.70 | 9.04 |
| Five short turns | 12.65 | 11.69 |
| Three live workers | 20.38 | 19.65 |
| One 4,097-line answer | 13.32 | 13.48 |
| Saved chat at turn 4 | 13.85 | 13.53 |
| Saved chat at turn 34 | 36.00 | 26.65 |

At turn 34 the ranges were 30.75 to 41.25 MiB and 25.90 to 26.74 MiB.
Median CLI time to the stub changed from 19.39 to 16.24 ms. Interactive
turns two through five changed from 3.75 to 3.35 ms. These small timing
differences do not establish a speedup on a shared machine. The tall
reply still cost about the same amount with either allocator. In one
longer run with the C allocator the 100th saved turn held 73.23 MiB.

## Sending another request after a large tool result

The command allocator now uses the thread-safe C allocator below 128 KiB
and direct pages at or above that size. A resize across the boundary
requires a copy so the length always identifies the allocator that owns
the buffer. Startup and child mode keep their own lifetimes. This change
sets no global allocator options.

A Linux diagnostic used 300 synthetic session messages, including 50
large tool results. The file contained 4,597,555 bytes. Compaction was
off. Each of ten requests included the end marker of every result. The
last request was 4,499,337 bytes. With the C allocator alone a ReleaseSafe
build held 43.10 MiB of process-tree PSS at the last reply. Setting the
C library's mapping threshold to 128 KiB in a separate test process brought
that to 19.85 MiB. This motivated testing the size boundary in code.

In a separate comparison of three Linux **debug** builds, PSS after turn
ten was 67.82 MiB for the C allocator, 48.93 MiB for the Zig SMP allocator
and 44.97 MiB with the split above. Each figure is one diagnostic run.
These numbers include debug code and cannot predict the release footprint
or Windows private commit. The boundary tests cover both directions of
resize, alignment, contents and release on another thread.

## Session save peak

A separate input buffer lets the writer release the original file before
serializing its replacement. The B6-F4 publication test fails the first
input allocation, verifies that the queued change survives and retries.
It checks the retained 64 KiB prompt, answer and session name.

In a Linux x86-64 debug check, 48 large user messages plus a retained prompt
and a sibling made a 12,593,196-byte file. The request used 12,586,230
bytes in both builds and excluded the sibling. A local provider held the
request for 550 ms and then returned a short final answer. The highest
resident size sampled after the reply fell from 173.75 to 161.51 MiB.
This was one run per version. Saving still parses and serializes a whole
document and the peak can be much larger than the final live chat.
