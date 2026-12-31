# Lessons Learned

## Put a rule about what leaves pz where requests leave

A check at the start of an agent is not enough: the child looks its model up again, summaries and the advisor use models of their own, and a session can change its model. `NativeRoute.start` sees every request with its final provider and id, so the lock of a private session is there, and the earlier checks only give a better message. Compare the provider and id the route really calls, never the name somebody typed.

Look for the ways around the one place before you call it the only one. `--provider-cmd` and the keys for the web tools did not pass it.

A state that protects something opens only on the person's word. Undo, a branch, a new session and a file that cannot be read all keep it closed.

One process runs several sessions one after another: going to another project starts the run again with the first command line. State that protects something must not be set from it, only added to.

When a child gets a name it did not get before, test it through the child's own command line. `--model vendor/flash:0731` is an error there, and a harness that skips the parser never shows it.

Test both footers. The marker was right in pz's own one and missing in the one the Spark package brings.

## Use the same saved shortcut everywhere dictation can start

Load the profile's shortcut for the composer, model picker, recording meter and both help views. Leave the microphone closed when changing the shortcut. Offer an arrow-key list and an Off choice so a user can avoid keys intercepted by the laptop. Check all three assignments under the existing file lock and keep an unclaimed function key for the subagent list.

Do not assume a function key reaches the terminal. Test that the former key leaves a draft untouched and that a replacement starts and finishes dictation after a restart. Keep the key editor in the test root so a filtered run actually discovers its tests.

Before the change the terminal timed out waiting for the typed text on either side of F9, and the input, keyboard editor and help tests all failed by name. A separate failing resize test caught the last item scrolling out of sight. On Zig 0.17.0 the combined Linux filter passed 94 tests with no failures, including keyboard-only setup without the speech pack and a restart with dictation shortcuts disabled. A real terminal at 32 columns by 9 rows kept Off and its controls visible after resizing. The recording exercise used a synthetic helper.


Keep queued input with the voice action even when recording cannot start. An Enter just beyond the 256-byte read window used to submit a preserved draft after cancellation. Check for waiting input before accepting a transcript, during cancellation and while draining subsequent reads. A terminal with a synthetic helper reproduced the failure before the fix and then preserved the draft at byte 257 and byte 1,025. The missing-pack and narrow menu tests also failed before their fixes.
## Verify the selected speech profile again when acting

List local models without opening an audio device. Keep separate selections for input and output. Show the size before an explicit download and reject stale choices under the settings lock. Pass the selected bytes to the decoder only after checking their lengths and digests.

Do not let a catalog supply native code or refer to additional tensors outside the checked graph. Keep the HTTPS client inside the cancellable helper. Exercise cancellation against a stalled transfer and verify both the socket and the writer lock are released.

The first keyboard test timed out on the missing STT row. The completed Linux voice filter passed 58 tests with one Windows-only skip. The independent release checks covered 54 Linux helper tests, 9 decoder tests and 12 packaging tests. A custom speaker remained usable after its source file was removed. A damaged weight was rejected. All 60 synthetic English transcripts matched the previous decoder. These checks used synthetic audio and a silent output device.

## Keep a voice shortcut local and cancellable

Start capture only from an explicit foreground action. Check the same policy for the assigned shortcut and the literal slash command. Show microphone state and a deadline even in a small terminal. Consume the finish key and leave the transcript as one editable insertion.

Exercise the real keyboard with a synthetic helper in an isolated install tree. Never probe an installed microphone from a test. Drain a queued result when a stop races with helper exit, and decode the exact model bytes whose digest passed. Reopening a checked path can select different bytes.

## Use the configured server in both tool admission paths

Build the policy path from the effective server and remote tool name in
both the registry and direct hub admission. A literal default server can
reject the configured allow rule or miss a narrow deny ahead of a broad
allow. Exercise both directions and keep the delegation limit in place.

## Check the same build inputs on every host

A checkout can have the expected Git object IDs and still give Zig a
different fixture on Windows. Pin shared text to LF and keep byte-pinned
fixtures outside text conversion. Preserve executable modes on scripts
that other launchers invoke directly.

Use the caller's PATH, ZIG and PI_BIN for the UX tools. Resolve programs
independently of the isolated profile HOME. Keep the selected Zig cache.
Exercise both paths with spaces and close both command output streams
after draining them.

## Release the session input before writing its replacement

A flush can own its document in an arena without keeping the entire raw
file there. Allocate the input from the writer's backing allocator so
it is free when parsing and hashing finish. Keep the same revision check,
lock and atomic replace. Exercise a failed read and a successful retry
with the document arena still alive. Check the renamed session by entry
type because session metadata need not be the final log record.

## Keep the read deadline through an internal wake

A bridge thread can signal after the receiver drains its bytes. An
internal wake can then produce no readable descriptor while a response
is still pending. Retry against the original absolute deadline. Resetting
the timeout on every wake can wait forever. Treating the first empty
wait as expiry can discard a valid steer response or a large answer.
The forced-wake check failed on both Linux trees before this change.
It now waits for the deadline and reads the next complete frame.

## Measure the first prompts after opening a large session

A short saved chat missed heap retention after several multi-megabyte
requests. Keep the same tool results in every request and verify their
end markers. The command allocator releases large buffers as pages.
Exercise grow, shrink and free across threads. Do not tune the user's
process environment to make a benchmark pass.

## Keep benchmark setup out of the sample

Check what a new profile starts in the background. An empty Codex profile
can clone its plugin catalog while a prompt is in flight or while the
fixture removes the directory. Disable discovery at the source, limit Git
to local files in the test environment and check every sample completed.
Do not use a partial file for a median or treat an offline Git failure as
proof that the client stopped doing setup.

## Watch the worker that owns the request

Updating the parent stub alone leaves the child idle. Send the
request before trying to cancel it. Ignore an unknown or stale ID. Keep
a queued cancellation in order, and close the steering window before
publishing a terminal state. Read and write against the same run deadline,
including the handshake and partial frames.

Check descriptors before child cleanup on the first spawn as well as during
parallel spawns. Zig 0.17 opens the cached null device lazily for ignored
streams. Open it with close-on-exec before spawning and duplicate it onto
standard error. A process-wide sweep before the lazy open misses that file.

A streamed answer can be visible before a turn has finished. Only show
answer deltas in the worker preview. Keep reasoning and tool arguments
out of it. Check the inspector in a real terminal with a draft, a worker
about to time out and another still running. At 28 columns even the stop
key can push the timeout count off screen. Reserve space for whole counts.
Wait for the visible state after Escape before typing into the editor.

Measure a chat that actually saves the last reply. An unsaved chat misses
replay costs. Free per-turn data, scope the scratch space for each RPC
frame and reuse one scratch row when encoding a large reply. An append-only
terminal capture can itself stall a test if every read searches every old
frame. Search the new bytes plus the overlap needed for a split match.
See [the workload and measurements](docs/ram.md).

Give the model's replay events their own arena at a stable address. The
file buffer can go away before projection, the decoded document before
the first read, and the event pages when the reader closes. Avoid passing
the display loader an arena that retains the large values it trims.

On Windows, run a real child. The parent pipe that Zig opens for writes
cannot reliably answer a quota query. Select nonblocking byte-stream mode
and test a full pipe with an unread hello as well as a long echo. A chat
memory check needs the child process handle, never the shell's counters.

Wait for the final row a test will inspect. A single terminal repaint may
span several reads. In a multi-request SSE fixture, serve the next request
after the complete response even if the previous client is slow to close.

## Keep the selected provider and the request destination together

A reload can change the order of equal model IDs. Enter accepts the
picker's first row. Prefer the current provider's exact ID within the
existing scope, even beyond the display cap. Preserve explicit navigation.
When changing providers, resolve the old model before changing the label.
Keep literal slashes and decline a change if it would reinterpret the ID.

Before this fix, the picker test and two Linux PTY runs selected the
128k provider instead of the active 64k provider. A loopback request
also reached the old endpoint after an explicit provider switch. With
Zig 0.17.0, all 18 focused tests passed. Six live selections each in a
saved session and in memory verified the footer, model, request path and
credential owner after two reloads. A live RPC model change followed by a
provider change sent the prompt to the selected endpoint with the bare ID.

## Keep summary bookkeeping out of terminal output

A session can have hundreds of ordinary messages and no tool calls.
Counting skipped messages and writing a diagnostic to stderr corrupted
the visible draft in a debug terminal. The cancellation PTY reproduced
the stray text twice. Keep the screen assertion and check the PTY byte
stream for the diagnostic as well. Tool-call extraction is unchanged.
On Linux with Zig 0.17.0, all 32 targeted tests passed after the change.

## Keep native compaction responsive through the save decision

Run native and Pi compaction through the same interactive worker lifecycle.
A terminal interrupt stops the provider until the atomic save begins.
Use the native request format and route, report timeouts and leave the
source log intact on cancellation. A maximum-output stop may have no
error. Run at most one compaction for it, and hold follow-up prompts if
that attempt is interrupted. Check for a real hangup when a redraw fails.

On Linux with Zig 0.17.0, a delayed provider on a synthetic seven-turn log
was still active 1.15 s after Escape and 1.1 s after terminal disconnect.
Both PTY checks failed waiting for a progress indication. After the fix,
193 focused tests passed, including a timeout with no file changes and a
successful save. All 37 terminal and compaction checks passed again after
isolating the Windows path from the POSIX hangup poll. TLC rechecked 35 states in ManualCompaction and rejected
both the missing join and the canceled save. The rename remains final
once the saving phase begins.

## Distinguish terminal hangup from an idle poll

Timed terminal reads can return zero without a hangup. Poll first, drain
final input and stop waiting at EOF. Retire a closed wake descriptor and
give a terminal hangup priority over another worker notification. In a
foreground job, cancel instead of accepting queued input. Preserve genuine
descriptor errors. Exit via the existing cancel and join path without
redrawing a closed terminal. Leave questions owned by another session
unanswered.

Three detached Linux PTYs still consumed CPU 1.05 s after disconnect.
On Zig 0.17.0, 266 focused tests passed with five skips. In six live tests
the client exited cleanly in 3 to 64 ms with saved and private sessions,
an unanswered provider request, a shell command, import confirmation and
Pi compaction. Active leases cleared, the shell child was reaped and both
requests disconnected. The canceled summary left the log unchanged.
TLC explored 153 states and detected all six deliberate faults. These
tests cover terminal EOF independently of SIGHUP.

## Reserve local actions before prompt expansion and queuing

Check the command name, its expanded value and alternate submit paths.
A synthetic provider received four local commands in the original PTY
run. It received none after reserving clone, import, trust and llama.
Clone preserves the active branch and its latest name and labels. Stage
and validate a local import before switching history. Preserve the active
provider, model and thinking level. Require confirmation because the next
prompt can send that history. Only a successful history change should
discard a staged attachment. Switching a preset must keep it.

On Linux with Zig 0.17.0, 304 focused tests passed and one was skipped.
The RPC test rejected seven submissions with an empty queue. Saved and
in-memory PTYs exercised cancellation, missing and invalid files, a
confirmed import, subsequent provider requests and unchanged originals.
Only three intentional prompts reached the provider per conversation.
TLC explored 24 distinct states and rejected six control defects.
Interactive imports are limited to local JSONL files up to 8 MiB.
Trust and llama.cpp commands explain configuration only.

## Keep session reports and the model footer current

Read a snapshot of the active session even if it lives only in memory.
Use the latest valid response for context, and lifetime totals for the
chart. Wait for fresh usage after compaction. Resolve the exact model in
the current registry before using a Pi default. Update footer facts when
the selection changes and when a reload replaces borrowed pricing tiers.

Zig 0.17.0 on Linux passed 213 focused tests. The original in-memory
report failed both terminal runs. A forced allocation failure also caught
a leak while escaping a long label. Two-turn terminal runs in memory and
on disk showed 128 active tokens and 256 total. Reloading from 32k to 64k
and back changed the footer from 0.4% to 0.2% and back. Two provider
switches and three qualified model switches matched the report at 32k,
64k and 128k. Only the two ordinary prompts reached the test provider.
An unavailable model limit remains unknown. Context is an estimate and
does not reserve the next answer.

## Publish queue state before acknowledging its change

Reserve output before editing the Pi queue. Keep ownership of its borrowed
text through the flush, release the queue mutex for the write and restore
failed claims. A failed launch leaves the previous snapshot intact. A started
batch publishes one removal snapshot before its first turn event.

Zig 0.17.0 passed 54 focused checks after the lock probe caught a flush
under the queue mutex. Three live runs delivered nine ordered snapshots
each. Three tool runs showed steering before the next provider request and
follow-ups after the turn. The RpcQueueUpdate model explored 18 states
and caught four deliberate faults. The model covers two writers and treats
each successful record as atomic. A client must still drain the output pipe.

## Keep RPC attachments with the messages that own them

Validate the whole message before announcing acceptance. The parser, the
pending queue and a retry each have different lifetimes. Pair text and image
groups in one list and copy both at handoff. Keep the queue reply text-only.
Validate the image bytes even when automatic resizing is off. Discard the
entire oversized input line before reading another request.

On Zig 0.17.0, two submitted images initially reached neither history nor
the local test provider. Both now arrive in memory, new and resumed sessions.
The malformed-image regression failed before the fix. The final decoder
run passed 119 tests with one skip. Both settings rejected six invalid samples
and retained four valid formats. The RpcAttachments model checked 49 states
and rejected five deliberate faults. Decoding checks the formats supported
by the existing image readers. The Pi input cap is 8 MiB including framing.

## Match the Blackhole provider budget to its effective settings source

Validate the optional idle budget before applying a layer. A higher
invalid value used to mask a valid project budget of 6,300 ms, leaving
the observer with the profile's 8,100 ms instead. Keep the package's
raw key attribution separate from the setting the worker can use. Zero
is a valid override and disables the limit.

A forced observer inspected the socket budget at the provider entry in
15 combinations of file, process, session and inherited settings. Each
case checked the effective layer, settings value, restoration of the
outer socket budget and absence of partial observations on failure. Both
a mock panel and a real keyboard run verified the source label when a
project and an environment override were invalid. The combined
Linux run with Zig 0.17.0 passed 135 checks with two skips.

## A peer's timeout and last activity are different clocks

Publish the earlier request or idle limit while waiting or streaming.
Use the operating system's awake clock to compare deadlines, refresh the
dashboard and throttle progress writes. Keep wall time for activity
labels. Peers that have no deadline stay readable. A countdown reaching
zero is an estimate. Only the owner can report a confirmed timeout.

The previous dashboard failed the real keyboard check at the missing
countdown in both layouts. With Zig 0.17.0 on Linux, 66 focused checks
passed and two were skipped. Two keyboard snapshots two seconds apart
confirmed the limit decreased. Mock terminals covered seven widths from
24 to 120 columns, a hidden peer and a confirmed timeout. A simulated
five-minute wall-clock rollback left renewal intact. Eight updates over
2,400 stored rows allocated zero additional bytes in applyPresence.
That measurement excludes discovery, drawing and changes of owner.

A two-terminal loopback used a 3.2 s idle limit. The provider sent one
chunk after 1.45 s, then stalled. The peer's published deadline moved
by 1,451 ms. Its dashboard showed the countdown during the request and
a confirmed timeout after 4.67 s. The prior run showed both live phases
without a countdown.

## Run and cancel Pi RPC shell commands independently of the model

A request read during a shell can still be waiting in the input queue
when the process exits. Freeze the pending count with the reader lock and
dispatch those lines before joining and starting a held prompt. That keeps
a second command from running and a delayed abort from hitting a new turn.
Keep the shell's UTF-8 and escape state across reads, truncate its rolling
text as a user command and remove unpublished logs after a failed save.

Zig 0.17.0 on Linux passed 125 focused tests with 98 skips. The RpcShell
model checked 160 states. Seven deliberate changes produced the expected
counterexamples. A live client paused reads while submitting 160 state
queries. Before the fix both commands ran. After it, only the first one
reached history and a model abort left the held prompt intact.

The 14 live checks covered disk, fresh and in-memory sessions, restricted
tools, cancellation, simultaneous work, output limits and save failures.
Four cancellations of a 1.2 s command took 10.6 to 12.2 ms. A 21,000-line
command streamed 114,894 bytes, saved a matching private log and returned
2,000 lines. A 250,000-byte line ending in LF returned 51,200 bytes instead
of zero. The Unicode fixture stopped at a complete character at 51,198
bytes. A moved session produced an error without recreating its file or
leaving an inaccessible log.

Custom shell settings and extension overrides are outside this path.
The RPC dispatcher serializes shell execution and model work.

## Synthetic border fixture

Use a fictional provider and model for the narrow Spark test. A label
in the earlier fixture matched the repository privacy list. The updated
names keep the same display width. All 33 targeted checks passed on Linux.

## Show when a response is still finishing

The first reply and even the session file can appear before the live
worker releases the writer. Show Finishing while a normal stop awaits
collection. Delay the completed-turn count until join. Keep the spinner
moving, leave room before the Spark model name, and restore the live
request timer if a continuation starts in the same worker.

The prior terminal check could submit /compact during a write and get a
busy response. It now waits for the file and the completed turn. A mock
terminal reproduced the missing status and the 24-column overlap. It
also exercises a second request with a controlled clock. The final set
of 114 Linux checks passed with Zig 0.17.0.

## Keep shell drafts out of model queues

Check the expanded draft before the editor records or clears it. An
alternate submission cannot queue a shell command. A running or unjoined
turn owns the writer. Cancellation holds ordinary queued messages for
manual recovery when a shell draft occupies the editor. Incomplete
prefixes and a leading bang from a restored template also require an edit.

The first tests reproduced queueing and mixing on restore. The fixed
keyboard test interrupted a stalled response, kept the command and then
restored just the ordinary follow-up. The ShellDraft model visited eight
states. Removing each of four guards produced a counterexample. The
combined Linux run passed 520 tests with one skip. All 30 follow-up checks
passed with the template, prefix and unjoined-worker cases.

## Reopen each shell execution as a separate row

Pi commands have no tool call ID. Rendering two empty IDs as ordinary tool
results merged their output. Restore each user command as its own block
with an exit or cancellation status, optional log path and exclusion style.
A local ! submission now appends one typed result. A !! submission creates
no entry. Before the first conversation message, replay takes an owned
snapshot of pending commands without creating a session file.

The terminal tests open a two-command file in regular and fullscreen mode.
The first command exits with code 7. The second is excluded and cancelled.
A saved and a local-only submission left one result in memory. Allocation
failure injection checked partial rows, and a separate test checked the
lowest signed 64-bit exit code. The combined replay and UI suite passed
126 tests on Linux, followed by a passing exit-code boundary test.

## Backspace in a ConPTY redraw

A Windows x64 history test captured a trailing space, backspace, cursor
control and an exclamation mark. The virtual screen kept the space.
Move the cursor left by one cell, stop at the margin and clear deferred
wrap. The regression failed with the original parser. The split redraw,
both margins and the unchanged history keyboard test pass on Linux.

## Shell history and model context

Keep Pi bashExecution metadata on the event through import, memory replay
and publication. Prefer the canonical privacy flag to stale native metadata.
An included command opens a user turn with its command, output and exit
status. A command marked excludeFromContext remains in the local transcript.
It stays out of requests, both summary paths, Blackhole observation and
recall. Prior summaries and observations are unchanged.

A loopback provider originally received an excluded result as an orphan
tool message. With the fix, two local results produced only the permitted
command in user context, including its nonzero exit code. Tests for a stale
native copy, a native summary and live observation failed independently
before the final changes. All 50 focused checks then passed on Linux
with Zig 0.17.0.

## Per-model thinking levels in the settings panel

Honouring modelThinkingLevels during RPC selection exposed a map as an
editable scalar in the terminal. The editable-row test caught the mismatch
on Linux and Windows ARM64. Show the profile entry count and explain where
to edit the map. The panel never cycles this row or shows its provider keys.
The model selector still resolves project and global overrides separately.

On Linux with Zig 0.17.0, 103 combined tests passed. A mock terminal checked
the value and file contents before and after Enter. The keyboard test
selected the row, read the edit guidance and confirmed byte-for-byte
preservation of the profile.

## Isolated staging for session writes and exports

A nested writer could consume the outer writer's temporary file. Create
an exclusive private staging file per operation, sync and close it, then
recheck the destination before committing the rename. Clean up only the
staging file created by that operation. Reject aliases of the source
session across HTML, Markdown and JSONL destinations. The checks protect
against accidental source replacement. They cannot guarantee safety if
another process changes path components during the rename.

The nested writer fixture reproduced the lost rename and now passes.
On Linux Zig 0.17.0 the combined suite passed 1,239 tests with 19 skips.
The final focused run passed 77 with three skips.

## Command discovery and HTML export over Pi RPC

List the scope and source of loaded prompts and skills. A first line of
prompt content can contain private context, so return only an explicit
description. Apply policy to both the command and its parent. Check
login restrictions again after expansion. Enforce the eight MiB bound
during substitution, including for queued prompts.

In a synthetic 14-command run the direct, steering and follow-up paths
rejected 2,048 repeats of an 8,192-byte argument in 14.42, 15.13 and
14.70 ms. Only the valid prompt reached the loopback provider. Both
HTML destinations produced the same 1,450 escaped bytes with mode 0600
and preserved a neighboring temporary file. Linux Zig 0.17.0 passed
344 tests with six skips. The SessionExport model visited 26 states
and caught all three deliberately broken variants.

## Selecting Pi branches and reporting compaction

Resolve a typed switch request to an exact file in the active session
directory. Reject a queued switch or clone before deferring work. Keep
the original file intact and publish a child only after preparing its
selection. Carry the current labels of retained entries and redirect any
compaction boundary that pointed at a removed label. Build the summary
reply before saving so an allocation failure leaves the file unchanged.

In a synthetic 17-request run a clone and two user forks preserved the
source byte for byte. An assistant target, a missing path and an empty
clone failed without changing the selection. A private in-memory run
retained four messages on clone and two on fork, with no transcript on
disk. Both requests to summarize a 4,800-token fixture carried the custom
instructions. The saved entry and the reply had identical summaries, file
details, token counts and first retained IDs.

Zig 0.17.0 on Linux passed 867 combined tests with nine skips.

## Retry cancellation and the end of an RPC turn

Expose a retry only while the backoff is interruptible. Claim cancellation
once and clear the wait on every exit. Stop classifying input as queued
before publishing the terminal event. A client can send its next prompt
as soon as it receives that event, even while the old worker is exiting.

The RetryWait and RpcHandoff models reached 18 and 12 states respectively.
Three deliberately broken variants of each produced counterexamples.

In 30 consecutive prompt pairs each second turn began after the first
ended. Three of twelve pairs had failed before the handoff fix. A client
that cancelled a 1,200 ms backoff saw the turn close in 7.97 ms with one
provider request. The following turn retried normally. Zig 0.17.0 on
Linux passed 224 focused tests with six skips.

## Selecting Pi models and saving runtime settings

Resolve an authenticated model by provider and literal ID before
interpreting pattern suffixes. Keep profile model overrides ahead of
built-ins with the same identity. Apply the new route to the first
streamed event and refresh compaction settings after branch navigation.
The active session owns model and thinking changes. Profile retry and
compaction switches change only after their settings file is saved.

Synthetic loopbacks with two providers verified ten requests, including
a return to a CLI-only provider and an ID that also names a model on
the other route. Both uppercase and lowercase built-in names worked
without a models file. A reopened session retained its model and high
thinking level. A moved session and a malformed profile both refused
updates without changing live state. With a 4,800-token transcript and
a 64-token recent budget the two summary requests used the selected
model, a 4,096-token output cap and the requested instructions. One
summary was saved with the expected first retained entry.

Zig 0.17.0 on Linux passed 634 focused tests with eight skips.

## Reading and naming a Pi session

- Keep the active context separate from the full transcript. Apply edits
  and compaction for messages and current usage, but count metered work
  on every branch. In a synthetic RPC session the active context used
  nine tokens while all branches accounted for 31 and a cost of 1.25.
- Carry the fresh-session decision from selection. A missing file could
  mean a new exact ID or a moved conversation. A live rename once
  recreated a moved file and reported success. The same probe now
  returns an error without creating a file. Publish a title before its
  notification and keep memory-only entry IDs stable across renames.
- Keep the strict JSON parser first. Pi history can round-trip isolated
  UTF-16 escapes, but that exception must not affect provider commands.
  Test valid nested input in both protocols as well as malformed input.
- The Zig 0.17 Linux run passed 454 focused tests with six skips.
  CLI probes covered both storage modes, a moved file, escaped keys
  and an 85-level ignored field in a state request. The tree test
  covers a chain of 2,048 entries.

## Steering after a tool batch

- Treat a steering message as delivered when its user entry is published.
  Preserve an uncommitted message on failure. A display failure after
  publication must never put that message back on the wire. A missing
  session at this boundary is a conflict, even when a single user message
  would otherwise be enough to create a new session.
- Check the live request, the queue and the saved file together. A loopback
  RPC run with one read tool, two corrections and one follow-up delivered
  both corrections exactly once in all mode and just the first in single
  mode. Before the fix the published count was one behind. With immediate
  publication it matched the file at five and four messages respectively.
  Neither request included the follow-up.
- On Linux with Zig 0.17, the focused run passed 440 tests including mock
  and PTY checks. TLC explored 92 distinct states for ToolSteering. Four
  deliberate changes broke the corresponding invariants.

## Credential selection on provider changes

Use the resolved provider when choosing credentials for a replacement
client. A CLI key wins for the initial provider and when returning to it.
A different provider must use its own configured credentials. The same
rule applies on reload and to a qualified model reference.

Two synthetic three-request loopback runs switched providers and then
switched back. Before the change the middle request used the first key.
After it, each request used the expected key. The second run included
a model ID that was also a reference to the first provider. Linux with
Zig 0.17 passed 140 focused tests with eight skips, including allocation
failure and transport replacement checks. A separate Linux replay of both
Windows transport fixtures passed all six checks.

Resolve a Pi command-line provider before filtering the catalog or
interpreting a slash. Without this step, a provider with no stored key
can disappear from the list and its literal slash ID can select a
different provider. Exact native and custom names win. Reject ambiguous
case variants and keep the original binding across a reload.

When a key has a configured provider, constrain automatic model selection
to it even when no explicit provider flag was used. Two providers that
shared one model ID exposed this bug in both Windows jobs. The same
startup test reproduced it on Linux and now checks the exact refused
dialect through all five entry modes on every platform. With Zig 0.17.0
the combined Linux run passed 180 tests with eight skips.

The expanded Zig 0.17 Linux run passed 270 tests with eight skips.
Five synthetic loopback runs sent all 11 requests to the expected
provider with its matching key and model. This covered a command-line
key as the only credential, a literal slash ID, case variants and a
round trip to a second provider. A conflicting selection caused no
outbound requests.

## Prompt search and queued drafts

- Keep search in the same process-local history as Up and Down. Check both terminal layouts. Enter loads a match for editing, and closing search leaves draft text, cursor and paste markers untouched.
- Classify login commands after paste expansion and before queueing, path completion or template expansion. Never splice a login argument into ordinary queued prompts. Test Escape during a delayed request with both an ordinary paste and a login draft present.
- Expand long pastes before the editor retires their backing data. The unfixed run restored a literal marker. The updated mock test checks the entire text and the terminal test edits its final characters.
- Zig 0.17.0 on Linux passed 64 history, routing, hotkey and terminal checks with one skip. Login arguments can still be visible while typing. The privacy checks cover pz history, dispatch and transcript output.

## Live progress and retry dates

- Reuse the existing dashboard index when only activity changes. Check all owner metadata before updating any row, and copy labels from temporary scans.
- Do not rebuild saved history on every progress tick. With 2,400 saved rows, eight updates allocated 10,392,288 bytes before this change and zero after it. The measurement covers applying a stable peer scan, excluding discovery and drawing.
- Check date hints against an injected clock and a loopback server. A past date permits an immediate retry. Keep a malformed date distinct so jitter can still apply.
- Zig 0.17.0 on Linux passed 77 focused checks with two skips against a four-test no-match control, including peer keyboard navigation and provider policy.

## Blackhole replay and compaction

- Reconstruct the selected branch before projecting append segments. Require exactly one matching visible fallback, and preserve changed text, images and metadata. Never use a repeated tool ID alone as proof of identity.
- Test both orphaned segments and oversized counts. Validate the wire format before checking casts. Exercise failures after temporary chain allocation.
- Treat absent, zero and positive timeouts separately when changing scope. Check a saved setting by reopening it. Exercise cancellation through the final check before writing the summary.
- Zig 0.17.0 on Linux passed 239 checks with six skips on the combined settings, replay, HTTP and summary paths, including keyboard coverage. Integration with the large-session reader and prompt history passed all 121 focused checks. Provider cancellation can stop a cooperative transport promptly. Late replies from a provider that ignores cancellation are discarded.

## Pi profile and terminal checks

### HTTP idle limits

- Check the deadline when bytes arrive as well as in the watcher. Count raw fragments as progress. Keep response waits separate from the overall retry budget.
- Do not leave the local abort slot pointing at a retired stream. Join the watcher before releasing the stream and clear the slot before reuse.
- A synthetic provider delayed headers or a later body chunk by 950 ms. With a 250 ms idle limit the old build accepted both responses. The fixed runs ended after 318 and 330 ms including startup. All 15 loopback probes passed, including partial responses, backoff, disabled timing and both deadline orders.
- Zig 0.17.0 on Linux passed 101 focused HTTP and terminal checks. A wider integration run with the replay changes passed 269 tests against a four-test control.
- TLC 2.19 checked the two-request abstraction in `docs/tla/ProviderDeadline.tla`. `ClearLocal = FALSE` reproduces an interruption of an old socket. With the checked-in configuration all 70 distinct states passed. The model covers lifecycle ordering. Real sockets, keyboard cancellation and completion races are covered by the transport and terminal tests.


- Verify retry counts against a loopback server, including zero, a server veto, a delay above the cap and cancellation during backoff. Keep token refresh separate from an explicit retry budget.
- Use a unique edited string when waiting for a terminal redraw. The POSIX harness can match text from an earlier frame.
- Preserve document-wide title changes across branch selection without replaying messages from other branches.


## Displaying tool output

- Use the index for byte ranges. Inspect the actual role and payload of oversized records, including duplicate and escaped names. Validate the omitted suffix before clipping. Keep unrelated user and native metadata intact.
- With Zig 0.17.0 on Linux, all 70 applicable display, revision and replay checks passed with one skip. A combined run with prompt history, Blackhole replay and manual compaction passed 167 checks.
- In a debug build, four opens of an 8 MiB user-only session averaged 605.5 ms before and 612.8 ms after the final hint correction for a single record. With 32 records the averages were 603.5 ms and 619.3 ms. These small synthetic samples measure the cost of structure checks. They do not establish a speedup.

Linux CI exposed two timing assumptions in existing tests. A duration label
can clip the thinking preview at 40 columns. Check the narrow header and
the full preview after resizing. Wait for the shell to report the child's
PID before testing cancellation. Both failures reproduced with a nonzero
duration and delayed shell startup, then passed under the same conditions.

## MCP connection status

Count elapsed time for the connection summary. Four redraws can occur
before the terminal reader sees a single frame. A Windows x64 run showed
the six-tool summary in the output pipe and an empty status row on screen.
The same issue reproduced on Linux with 128 polls at the same timestamp
and a real terminal snapshot after 400 ms. A one-second monotonic interval
passed both checks. Dismissing the summary must leave newer status text
alone. The focused Linux run passed 65 tests with eight platform skips.

## Terminal events and durable tool calls

A provider can fail before sending text. Open the assistant on the error
or stop so the final records carry the reason, including partial output.
Keep storage warnings separate. When the terminal append fails, close an
open run once and propagate the save failure. A committed assistant may
still be canceled between two tools. Announce dispatch only on tool events
or executable results and release the call metadata at the turn boundary.

In a Linux Zig 0.17.0 loopback check, the provider waited 950 ms before
sending headers or continuing the body. Both 250 ms deadlines settled in
249?253 ms, preserved earlier content and excluded late output. In a
separate fixture, making the session path unwritable after launch gave a
write warning and one final settlement in JSON and RPC. Both processes
exited with status 1. The writer tests also exercise allocation failures
and cancellation during a retry delay.

## Large-session replay

- Measure startup through the first real HTTP request. Check the selected branch, summary and outgoing byte count as well as timing and peak memory. The benchmark and limitations are in docs/sessions.md.
- Keep reader allocations out of the run arena. Prove that replay events live past reader teardown and that display-only documents cannot be published.
- Do not use normalized JSON as an unconditional substitute for source rows. Check exact bytes, trailing whitespace, migrated files and later in-place edits.
- The Zig 0.17.0 integration run passed 267 checks, including the fixed-memory, mixed-row, revision and display cases. Wider branch, fork and session-depth checks also passed. The reader still validates all rows.
- Point allocation-failure fixtures at the reader's work allocator. Disable optional in-place growth in deterministic allocation sweeps. Both failures reproduced on Zig 0.17.0 before the test repairs. All 53 focused tests passed afterward and the six-test subset passed four more uncached runs.

## The subagent tool resolves names in the parent (2026-12-08)

### Do More

- Resolve a name where the model's call lands, before a job or a process exists. The child then
  gets the resolved definition (body, model, thinking) over the RPC, so one resolver serves
  `/subagents`, `/run` and the tool.
- Give every channel failure a code of its own (`child_exited`, `child_timeout`, `child_rpc`). A
  `"{code}: {message}"` text with an empty code reads `: EndOfStream` and says nothing.
- When a tool's description names an action, make the action exist, and test the description
  against the fields the handler accepts.

### Do Not Do

- Do not keep a second lookup path for the same name (the child's own `.pz/agents` read). Two
  paths answered differently for the same agent.
- Do not describe a package feature the native tool refuses. The model followed the description
  into three blocking 15-minute calls.

## Queued prompts and session ownership

Keep a batch in the queue until a new turn owns all of its data. Copy each
prompt into overflow retries and retain the original order. A failed prompt
write makes the durable prefix incomplete, so avoid reloading that prefix
during compaction. A failed start leaves the text available for editing.

On Zig 0.17.0, 166 focused tests passed on Linux. A real terminal reproduced
the old session switch with a pending draft. The updated picker refused the
switch and Alt+Up restored the draft. Another terminal test checked two
distinct user messages in the next provider request. A separate mock forced
allocation failure while replacing the queue display. Steering at this stage
runs between turns. Delivery during a tool batch needs a separate boundary.

Parallel read fixtures need atomic counters. Windows ARM reported one effect
where the replay test required two. Count both dispatches and check each
call ID before reload. Keep the existing zero-dispatch assertion after
reload. Zig 0.17.0 on Linux passed 38 focused checks and four runs of the
36-test binary, including the failing Windows seed.

## Live save warnings and pending input

Check unread events under the completion lock. A worker can post its last
answer, status or save warning after the corresponding UI drain. Replacing
the turn at that point discards data. Drain it first and preserve queued
input when a session write failure ends the run.

With a synthetic session made unwritable after the first HTTP request,
the Linux PTY kept the answer visible, warned once and let the user restore
and edit the queued draft. The previous version sent it immediately.
The worker retains the first save warning and its final outcome without
allocating. Denying every worker allocation used to lose the warning. A
matching terminal error appears once. A separate provider error still
appears alongside it. Keep the restore shortcut visible even when the
number of queued messages exceeds the available rows.

Retain the hold until restoration succeeds. A subsequent background
turn used to send the drafts. If a watchdog or diagnostic supersedes
the original error, matching error names alone cannot decide which
one to show. Test out-of-memory failures before and after the notice.

On Linux, Zig 0.17.0 passed 527 of 553 focused tests with 26 skipped.
Both terminal layouts restored and edited seven queued drafts. TLC 2.19
checked 303 states in LiveCompletion and rejected all four negative controls.

## Interactive shutdown and redraws (2026-11-22)

- Send the quit command through a real terminal after the mock MCP server receives
  its first discovery request. Check the exit status and that the child was reaped.
  The same scenario exposed a Linux event-loop crash after the manager tests passed.
- Compare terminal bytes and final screen rows on the same workload. A relative
  cursor move replaces an absolute one without reducing the number of moves.
- Preserve every combining mark when rewriting an unchanged cell. An ASCII-only
  gap fixture passed even when a redraw erased the accent from a neighboring cell.

## Interruptible compaction and foreground commands

Give each compaction a single decision between cancellation and saving,
immediately before the atomic replacement. Keep the worker joined before
releasing the provider or the session buffers. The ManualCompaction model
covered 35 distinct states under TLC 2.19. Both negative controls violated
the expected invariants.

A foreground shell can ignore TERM or close both output pipes before it
exits. Continue polling after EOF and share the tool runner's bounded process
cleanup. In the terminal, distinguish a canceled control sequence from the
bytes that follow it. Never consume a pasted Escape as a stop request.

The focused Zig 0.17.0 run on Linux passed 275 checks with 55 skips. It
included real terminal sessions for manual cancellation, timeout, preserved
drafts, ignored TERM and early pipe closure. The 8 MiB queue ceiling applies
to retained input. A native console may also allocate temporary event records.

## Canceling process providers

Publish the callback before writing the request. Keep the process identity
valid until the worker reaps the child. Retire the slot before classifying
a broken pipe. Otherwise an abort that reached the callback can still
start a retry. Windows assigns the suspended shell to a job before resume.
On POSIX a descendant that deliberately leaves the group is outside it.

Linux, Zig 0.17.0 debug, four build jobs. The regression uses a 2 MiB
request, a child readiness marker, a three-second natural exit and a
1.5-second bound that includes joining the worker. The retry race reproduced
on a deliberately broken pipe. The combined run passed 412 tests with
27 skipped. On the standalone provider branch, 39 tests passed and four
skipped. TLC 2.19 checked 47 distinct states of
[ProviderProcess](docs/tla/ProviderProcess.tla). Disabling the reap guard,
callback join, post-publication check or retirement before classification
broke the corresponding invariant.

## S1: the Linux suite hang (2026-10-31)

### Do More

- Translate the epoll flags a waiter cannot afford to ignore. `EPOLLHUP`/`EPOLLERR` mean "the
  operation completes now" (EOF or an error), so they belong in the `readable`/`writable` answer;
  kqueue and Windows already work that way. A level-triggered HUP that the wrapper reports as "not
  readable" makes `epoll_wait` return immediately for ever: 99 % CPU, no child left, no timeout armed.
- `strace -f -c -p <pid>` before believing a hypothesis about a busy loop. Three seconds here named
  the syscall, the fds and the flags (`epoll_pwait` returning two `EPOLLHUP` events ~26 000 times a
  second, with no `read()` at all), and killed a plausible cross-test-state theory outright.
- Reproduce a suite hang in a file `src/tests.zig` imports *directly*: a temporary test there is
  selectable by name, and it hung the same way in 30 s instead of after 300 tests.
- Check that a filtered run selected anything. A "green, 7 s" shard can be a shard that ran 0 tests.
  Look at the pass/skip counts (`--summary all` prints `run test N pass, M skip (total total)`), not
  at the exit code.

### Do Not Do

- Do not read `zig build test -Dtest-filter=<file>` as a file's tests. The filter is a **prefix of
  the fully qualified test name**, and only a file `src/tests.zig` imports directly gets a name of its
  own (`core.tools.pi_ls_test.test.CC1b …`). A file reached transitively (e.g. `core/tools/bash.zig`,
  imported by `builtin.zig`) is not selectable by `core.tools.bash`; only the directory prefix
  (`core.tools.`) reaches it. This wasted a day of the S1 bisect: the "every file is green
  individually" table was a table of runs that selected nothing.
- Do not pass `.iterate = true` to a directory wrapper and drop it in the backend. On Linux the leaf
  was opened `O_PATH`, so the first `getdents`/`seek` on it hit `EBADF` and std panicked
  ("programmer bug caused syscall error"). A test that only lists *after* the wall would have caught
  it; none ran before S1.
- Do not write a `switch` over `posix.errno(rc)` that handles every error but `SUCCESS`: the success
  path falls into `else => return err`, and the code after the switch becomes dead. That is how a
  symlinked component the wall refused was reported as NotFound instead of Denied.
- Do not trust a mitigation that skips a test "because the runner hangs": the two
  `src/core/tools/test.zig` tests skipped for S1 were the reproduction, and they pass now.

## RPC during a streaming prompt

Keep stdin, provider work and complete response writes separate. A pipe
reader must make progress with the writer still open. Wait for the worker
before releasing its request, sink or session, and never hold the output
lock while joining it. Count the selected saved context for state queries
and omit credentials and transport options from the model record.

On Linux with Zig 0.17.0, a loopback provider delayed headers for 1.75 s.
Before the change the state reply took 1751.2 ms and abort arrived too
late. With concurrent input the state reply took 0.2 ms, reported an active
turn, and abort completed in 0.6 ms without a late answer. These are single
synthetic observations with an open pipe. Commands at the 128 KiB limit
also passed with LF and CRLF, fragmented writes and a final EOF command.
The RPC turn model explored 72 states with TLC 2.19. Three negative
controls violated their intended invariants. See [RPC mode](docs/rpc-mode.md)
for the commands that still wait for the worker.

## CORE-05b review 2 fixes (2026-10-24, 2026-10-25)

### Do More

- Sweep a cancel across every sample a call takes (a source that reports "cancelled" from the k-th `isCanceled()` on,
  k = 1..N) and assert the target is never empty after an aborted write. One hand-placed hook cannot see the sample
  between the truncation and the first byte; the sweep found it by itself.
- Recheck an open handle by identity (volume serial plus file index) and kind (the directory and reparse bits). Every
  other attribute bit moves under a valid handle: a write sets ARCHIVE, a backup clears it, the indexer sets
  NOT_CONTENT_INDEXED. Test it with a pure table and with a hook that flips attributes between open and write.
- Do the truncation last: recheck, cancel sample, then `setLength(0)`, and nothing between it and the first byte.
- Verify a filesystem assumption on a real volume that lacks the feature. A 128 MB VHDX is enough (`diskpart`:
  `create vdisk file=... maximum=128 type=expandable`, `attach vdisk`, `create partition primary`,
  `format fs=exfat|fat32 quick`, `assign letter=R`, later `detach vdisk`), and `\\localhost\C$` is a free SMB share
  on any Windows host. Measured: `FileCaseSensitiveInformation` answers `STATUS_INVALID_PARAMETER` (0xC000000D) on exFAT
  and FAT32 and `STATUS_NOT_SUPPORTED` (0xC00000BB) over SMB. NTFS lets the switch change only on an empty directory.
- Gate a real-volume test on an environment variable and skip when it is unset, so the ordinary table never touches a
  volume it does not own (`PZ_C05B_NONNTFS_ROOT`, like `PZ_MW04_FIXTURE_ROOT`).
- Ask the installed Node before copying a belief about Pi: a missing drive is `ENOENT`, a missing share or host is
  `UNKNOWN: unknown error` (Node 25.9.0), not `ENOENT` as the brief assumed.
- Give a bounded wait one shape for every platform: wait `n`, kill the process pz owns, wait `n` again, then a named
  error (`pi_shell.reapWithin` with a scripted `io`), and test the shape with a script before testing a real child.
- Keep storage a kernel read may still write in the heap object that is kept alive, not on the reader thread's stack;
  then a reader that cannot prove its read finished can return, and the owner leaks the object instead of freeing it.
- Make a fake shell with a helper executable in a synthetic `%ProgramFiles%\Git\bin` of the test's temp directory and
  point the process environment at it (`ProcessEnv` restores it). Pi finds Git Bash there first, native finds it on PATH.
- Compile the whole executable (default `zig build`, no tests, `-Dgit-hash=...`) on every host and diff its error list
  against the base's. A scoped test run analyzes only what its selected tests reach: it never saw that
  `pi_shell.signalTree` called `PosixTreeIo.signal` from another file without `pub`, which broke every POSIX build.
  Linux now shows the same 4 errors as the base (`keybindings.zig` uname at comptime, `runtime.zig:776`,
  `bash.zig:153`); macOS cross-compile stops at `posix.kqueue` in the base `event_loop.zig`.

### Do Not Do

- Do not assume `zig build test -Dtest-filter=` works: at the base (4570ad56) `zig build test` fails before running
  anything (agent-child-harness: 27 "import of file outside module path" errors, because `core_agent_mod` is rooted at
  `src/core/agent.zig` and imports `../../test/...`). Run the scoped command with the helper paths appended to the
  generated `build_options` module instead (the same `addOptionPath` values build.zig would give).
- Do not put a heredoc around Zig or Python text that holds a backslash, even a quoted one: `\\[]u8` becomes `\[]u8`
  and `\n` becomes a real newline. Write the snippet with the Write tool and splice it with a script file.
- Do not write `_ = alloc;` for a parameter that a comptime-pruned branch uses: the discard is an error ("pointless
  discard"). A parameter used only in a Windows branch is used.
- Do not declare the same `extern "kernel32"` function twice in one file (a test fixture struct's declaration makes the
  second one an "ambiguous reference").
- Do not read an ARM64 or macOS compile as a test of Windows behavior; `--emit` proves only that it compiles.
- Do not let a panic stand for "cannot happen": a failed bridge stop is reachable (a reader blocked in a driver), so it
  is a named error for `unregister`, and `deinit`, which cannot return one, leaves the live reader's storage alone.
- Do not give a scripted test double an error set that is exhaustive for the production `switch` (`error{WouldBlock,
  BridgeFailed}` made `else => return read_err` an "unreachable else prong"); give it one more member of the real set.
  A test that passes only under its own sabotage proves nothing: run the sabotage and the unmutated tree both.

## CORE-05b first Windows run (2026-10-24)

### Do More

- Run a lane's Windows-gated tests natively before calling the lane done. They are skipped on the Mac, so four of them
  had never executed; all four failed on the first Windows run, each for a reason in the test, not in the product.
- Start a PowerShell fixture from the parent environment (`iog.environMap`). Windows PowerShell 5.1 started with an
  empty block prints "Loading managed Windows PowerShell failed with error 8009001d" (in UTF-16) and exits with
  0xFFFF0000; `SystemRoot` alone is enough. Pi passes the whole `process.env` (`utils/shell.js:115-126`).
- Make a fixture report its own failure. `runChildPi` maps every sink error to `Io`, so an error raised in a sink or
  cancel callback surfaced as `Io` or as a later `TestUnexpectedResult`. The fixtures now keep the first error and
  return it.
- Probe what reaches the dispatcher with a non-destructive tool. Native print mode has no approver, so
  `noteApproval` (`loop.zig`) refuses `write`, `edit` and `bash` there before dispatch; a Pi profile run has no
  approval step at all since CORE-05a (`noteApproval` returns early for `pi_turns`), so only the native cells need
  the non-destructive probe. A probe that must reach the dispatcher in every combination is `read`. Snapshot one
  summary cell per mode and call site (`native/turn=1;native/print=1;...`) so a failure names its combination.
- Prove a revived test is not vacuous: break the code it guards in a throwaway tree and watch it fail (launch cwd
  collapsed with `std.fs.path.resolve`, no abort check after exit, no Pi error cleanup, the capture flag off at each
  call site).

### Do Not Do

- Do not spell a Windows path in an ohsnap snapshot with doubled backslashes. A `\\` line is a verbatim Zig
  multi-line string and the pinned pretty renderer does not escape: `C:\fixture` is written `C:\fixture`.
- Do not take "expected 1, found 0" from inside a loop as a product failure before finding which iteration
  produced it.

## Pi tool execution results: read, write, edit, bash (2026-10-23)

### Do More

- Replay the installed tools' `execute()` over fixtures, and read what the fixture recorded before trusting it:
  14 of the 16 `read` cases of the first oracle were a `TypeError` (its fake model had no `input` list), not
  what Pi returns. The corrected script (`tools/pi_exec_oracle/exec_oracle.mjs`) runs the agent loop's
  `prepareArguments` and `validateToolArguments` too, and records the setup files of every case so the
  Zig replay recreates the fixture from the JSON alone.
- Generate unit vectors from the installed pure functions with a seeded generator
  (`tools/pi_exec_oracle/vectors.mjs`): byte-level chunk splits, invalid UTF-8, limits small enough to trim
  the accumulator's rolling tail. Quirks only show there: an empty tail snapshot prints `(no output)` under a
  notice that says `lines 2-1 of 1`, a lowercase drive letter survives `path.resolve`, a UNC root keeps its
  last separator.
- Judge the path that will be opened. The loop resolves a file tool's path once (`piResolvePath`), before the
  Plan guard, the policy, the approval and the tool; the tool keeps the model's spelling only for its texts.
- Run `checkAllAllocationFailures` over every path that builds a second result after a first one exists: it
  found a leak in `Accumulator.append`, and with the old ordering put back it aborts on the double free that
  an early `errdefer` plus `deinitResult` makes in `read`'s image result.
- Hand the policy the path in the form its patterns read. The policy splits on `/` only, so the canonical
  relative path keeps `/` on Windows; a `\` would have let `.pz\config` past the `.pz` rule.
- Before calling a test run clean, read which tests it selected: a sabotage that did not apply (a heredoc had
  eaten the backslashes of the anchor) produced a green run with a red label's name.
- A Windows child that writes to one pipe for both streams keeps the order of its writes; two pipes cannot.

### Do Not Do

- Do not patch Zig source with a Python script that sits in a Bash heredoc when the replacement holds a
  backslash escape: `n` becomes a real newline inside the string literal and a doubled backslash collapses.
  Use the Edit tool, or a script file made with the Write tool.
- Do not normalize a path twice (`@@a.txt` is `@a.txt` after one pass and `a.txt` after two): the loop
  resolves, the tool opens what it was given.
- Do not take `std.fs.path.resolve` for Node's `path.resolve`: it writes the drive in capitals and drops the
  last separator of a UNC root.
- Do not let the model fill a Pi-only argument field: a `pi` key in the arguments is replaced by the loop.
- Do not wait for a pipe after the shell has exited: a daemonized descendant holds it. Pi stops 100 ms after
  the last output.

## Pi openai-completions request (2026-10-23)

### Do More

- Replay an oracle through the whole path, not the writer alone: models.json text, `models_json.parse`,
  `resolveModelTarget`, the client, `chatBody`. The same cases also ran in the shape the loop stores a
  turn (one message per streamed chunk, one per tool call, the result right after its call): that shape
  is what a real session sends, and pi-ai's one-message-per-turn is not.
- Add the shapes the oracle lacks as a second, generated fixture (`tools/pi_wire_oracle/extra_oracle.mjs`)
  instead of hand-deriving expected bodies: parallel calls, orphaned calls, every compat key, every
  thinking format, the usage branch of the reply-length estimate. Pin each fixture by sha256 and count.
- When a scoped filter selects tests by name, list the tests that call what you changed
  (`tests that mention fn(`) and run exactly those: a changed signature breaks tests the filter never
  compiles.
- Check a streamed value's cost per chunk. pz stores every text delta as a message; joining them pairwise
  is quadratic in the answer length and an arena never gives the intermediate copies back.
- Keep a per-turn number on stored messages (`Msg.turn`) and attach the provider's usage to the last
  assistant message of the turn: the stop and the usage of a chat-completions stream arrive after the
  tool calls have run, so the tool results already stand between the call and its usage.

### Do Not Do

- Do not read a model's absent size as 0 in Pi mode. pi sizes a model `contextWindow ?? 128000` and
  `maxTokens ?? 16384`; pz's parse yields 0 for an absent field, and models.json cannot say `maxTokens: 0`
  (pi refuses it), so 0 is the absent value.
- Do not treat pz's `adaptive` thinking as "off" on the Pi wire: the unset level of a Pi run is
  pi-coding-agent's `DEFAULT_THINKING_LEVEL`, `medium`.
- Do not write `"x" ** n` in Zig 0.17 (the operator is gone; use `@splat`) or `std.ascii.indexOfIgnoreCase`
  (it is `findIgnoreCase`). Do not put backslash escapes in a Bash-tool heredoc, even a quoted one: they
  are collapsed, and a Python patch script then writes a raw newline into a Zig string literal.
- Do not give a compat or sampling setting a silent default: a key pi-ai reads and pz cannot write is
  `error.UnknownCompat`; a key pi-ai does not read is ignored, as pi-ai ignores it.

## Pi system prompt, context and tool surface (2026-10-23)

### Do More

- Replay what the model sees from an oracle of the installed package, not from reading its
  source: the 24 prompt cases, the 8 context walks and the 33 skill files each caught a rule
  that reading had missed (a falsy empty prompt, the second warning of a case-insensitive
  candidate, YAML `True`, `>-` folding, first-name-wins).
- Give filesystem walks a file system interface. An ancestor walk from a test directory under
  the owner's home reads the owner's own AGENTS.md; an in-memory Windows tree replays the
  oracle's exact paths instead.
- Write helper scripts to files (Write tool), not heredocs: backslashes and apostrophes in a
  heredoc body are rewritten or end the command.
- A test that only fails by panicking (`.?` on the result under test) aborts the whole test
  binary and hides the other failures; unwrap results of the code under test with
  `orelse return error.TestUnexpectedResult`.
- Importing a file into a scoped test pulls in that file's own tests; a loose filter such as
  "tool" then selects tests that need build options the scoped runner does not define. Use
  full test names as filters for existing tests.

### Do Not Do

- Do not use `effectiveToolMask()` for a Pi registry: on a GPT model it swaps edit and write
  for apply_patch, which a Pi profile run does not have.
- Do not treat `--tools` names as pz tools in a profile run: parse the raw list after the
  whole command line says whether a profile is selected.
- Do not let a Pi-shaped bash call (`command`) reach code that parses the raw JSON as pz's
  `cmd` (the approval summary did).

## Hub integration qualification (2026-10-21)

- Keep component evidence separate from product acceptance. A reviewed dispatch
  callback with synthetic authority does not qualify the app's real session,
  privacy, saved intent or remote job ownership.
- Use separate required monotonic and Unix wall clock callbacks. Compare filesystem
  mtime and event timestamps to wall time; use monotonic time for elapsed budgets.
  Equal millisecond samples do not prove timeout. Retain a finite attempt bound.
- Preserve canonical admitted workspace and write grants through retry/resume and
  durable restore. Re-resolving raw display paths can silently grant a different
  destination after an alias changes.
- Trace effective policy into real handlers. A protected-path evaluator can still
  be bypassed by default/no-policy callers; matching tool names does not establish
  equivalent path, handle, hardlink or delegation semantics across a daemon.
- Treat compiler/setup errors and zero selected tests as invalid verification.
  Normalize Windows path separators before comparing jj manifests, and verify
  reviewed immutable bytes after exact-file adoption.


## Session Notes (2026-10-20): final terminal validation

- An unlabeled `break` inside a Zig switch arm leaves the enclosing loop. Label
  the intended block when Enter must proceed to submission or an overlay should
  ignore an ordinary character. A helper predicate cannot prove outer-loop flow;
  exercise the actual binary.
- Ordinary input and cancellation polling have separate Escape ambiguity paths.
  Both zero-byte and WouldBlock timeouts must emit a buffered lone Escape while
  retaining incomplete CSI/SS3/paste sequences. Exercise the production read path
  with deterministic timeout/continuation inputs and then use real ConPTY.
- Test prefix Tab, exact-command Tab and true argument-picker Enter separately.
  `/resume NAME` exercises command arguments, not the argument picker.
- A prewarmed full-suite timeout remains inconclusive when focused tests and
  compile checks pass. Keep candidates separate from published releases.
- Compare embedded `--version` with the declared frozen source and record full
  checksums. A stale development stamp must not be presented as source provenance.

## Session Notes (2026-10-20): current Pi and bmcp audit

### Do More

- Identify the active launcher/profile before inventorying Pi plugins; package
  settings can exclude an installed extension while retaining its resources.
- Capture actual factory registrations, then qualify lifecycle-added commands
  separately. The factory inventory is a lower bound on the running surface.
- Syntax-check generated audit stubs before launching the product. PowerShell's
  native argument quoting can strip embedded double quotes from `python -c`;
  a malformed stub must not be reported as a product transport failure.
- Trace helpers into the runtime. Pi-format parsing tests pass independently
  of whether the product session store ever calls the parser.
- Compare tool schemas and behavior, not names: Pi's whole-list todo tool and
  bmcp's incremental scratchpad differ; shared Mstore and Blackhole are separate.

### Do Not Do

- Do not equate a successful MCP catalog listing with a tested tool call, or a
  core parity count with parity for the owner's installed plugins.
- Do not project durable Pi history through `pi_interop` and expect to retain
  all custom entries, labels and model metadata; retain the complete container.
- Do not report a fresh green suite when a cold build reaches the bounded
  deadline before producing test results. Record the timeout as inconclusive.

Hard-won patterns and anti-patterns from building pz. **Update this file at the end of every session** with new discoveries.

---

## Session Notes (2026-03-24)

### Worked Well
- When CLI and RPC share the same OAuth callback protocol, keep one shared runner for browser launch, callback wait, manual fallback hint, and completion; endpoint differences belong in `OAuthSpec`, not duplicated control flow.
- For auth/browser regressions, disabling `openBrowser()` under `builtin.is_test` is not enough; PTY/e2e runs spawn the real `pz` binary, so `zig build test` must inject an env guard into every run artifact.
- For provider OAuth breakage, diff the first-party client’s exact authorize host, scope set, JSON field order, refresh payload, and `Accept`/`Content-Type` headers; “roughly OAuth-correct” is not enough.
- Adding random entropy strings to parallel agent prompts breaks convergence — same-model agents with identical prompts find the same things and miss the same blind spots.
- Converting all `runPzPtySteps` tests to `runPtyInteractive` with wait-for-text sync eliminated an entire class of timing flakes (10 tests converted, 0 remaining callers).
- Adversarial plan review with 6 specialized agents (plan-critic, edge-case, reviewer, scout, auditor, destructor) on disjoint surfaces finds issues a single reviewer misses — 2 reviews × 10 rounds found 2 Critical + 59 Major issues.
- Many plan items turn out to be "already done" when checked against actual code — always verify before implementing (B5, D5, D10, D11, D12, D16 were all complete).
- The escapeBodyAlloc case-sensitivity bug (A10) was found by the security auditor agent — fresh context catches what the implementer assumes is working.

### Do Not Do
- Don't run tests 5+ times to prove stability — fix the root cause instead. Converting to wait-for-text sync is the fix, not longer sleeps.
- Don't use `runPzPtySteps` for new PTY tests — use `runPtyInteractive` exclusively.
- Don't skip plan review validation against actual code — line numbers drift as the file changes, function names get wrong, items get silently dropped.
- Don't claim `catch return` in `RealSleeper.sleep` is a bug — immediate retry on poll failure is correct backoff behavior.
- Don't assume `config.zig Err = anyerror` — it uses `@typeInfo` reflection to compute a concrete error set.

### Did Not Work
- Fixed-sleep `runPzPtySteps` approach for PTY tests — inherently unreliable, can't be fixed with longer sleeps.
- Trying to make the version check PTY test deterministic with server.join — the join kills the server before the version check thread can connect. Using skip on timeout is more robust.

## Session Notes (2026-03-20)

### Worked Well
- For SSE debugging, curl with `-D /dev/stderr` to dump response headers exposes content-encoding mismatches that are invisible in the application.
- Adding a temporary `std.debug.print` for response `content_encoding` and `transfer_encoding` in `http_client.zig` immediately confirmed the gzip root cause vs hours of guessing.

### Do Not Do
- Don't use `std.http.Client.Response.reader()` for SSE streams — Zig's HTTP client sends `accept-encoding: gzip, deflate` by default, and `reader()` doesn't decompress. Either omit `accept-encoding` (correct for SSE) or use `readerDecompressing()`.
- Don't assume API key and OAuth paths behave the same at the HTTP level — Cloudflare/CDN may compress differently based on request headers like `anthropic-dangerous-direct-browser-access`.

## Session Notes (2026-03-13)

### Worked Well
- Keep one local integration/debug lane and only 2-3 worker lanes; beyond that, overlap and flaky shared-surface debugging erase the parallelism win.
- Parallelize only disjoint dots, not “similar” dots; runtime/provider/session/core work tends to couple even when file lists look different.
- When a worker stalls or the wrapper goes silent, inspect the workspace state directly and reclaim the slot fast instead of waiting on agent status alone.
- For invalid UTF-8 at provider/session boundaries, use one shared lossy helper plus short-lived arena-backed `sanitizeMaybeAlloc` during JSON serialization; it preserves the existing JSON shape for valid text and only allocates on the bad-byte path.
- For property-built session events, copy generated `Id`/`String`-like data into explicit local storage before constructing slice-backed event structs. Method-call slices taken straight from generated values can point at short-lived temporaries and corrupt roundtrip/dupe properties.
- For compaction budget coverage, snapshot a compact formatted metadata string (`outcome/input/limit/kept/dropped`) instead of relying on `ohsnap`'s raw enum-struct layout; the string stays stable while still proving the important fields.
- For deterministic compaction fitting, compute one shared metadata pass over the full provider input text (guard, system prompt, conversation wrapper, footer, summary prompt) and reuse that in both budget checks and tests so suffix retention stays exact.

### Do More
- When a new property introduces helper generators, add one shrink-specific property in `core/pbt.zig` so generator semantics fail locally before they get buried under larger suite noise.

### Do Not Do
- Do not trust filtered `zig build test -- --test-filter ...` output as isolated coverage in this repo; the build step still runs unrelated PTY/e2e work, so note flaky external failures separately and keep one clean full-suite run for final verification.

### Did Not Work
- Trying to use standalone `zig test --test-filter ...` against the build-generated suite roots returned zero matching tests for imported module cases here, so end-to-end confidence still had to come from the full `zig build test` suite.
## Session Notes (2026-03-11)

### Worked Well
- For leftover retry/parser state tests in snapshot migrations, format the derived multi-field state into one compact `ohsnap` string instead of leaving a tail of count/wait/stop field asserts.
- For parser and protocol robustness, add the crap-and-mutate helper to `core/pbt.zig` first, then reuse it from real parser properties; that keeps the mutation strategy deterministic, reviewable, and shared instead of growing ad hoc `mutate*` helpers in each file.
- Before `jj workspace add`, move root to a fresh empty child; creating workspaces from a non-empty working-copy commit can base the new workspace on the parent commit instead of the intended integrated head.
- For cross-feature audit proof, keep the E2E harness under `src/test/`, feed it a mixed row set from real hook emitters where public (`auth`, `bg`) plus manual control fixtures where hooks stay private, and verify the sealed syslog bodies round-trip exactly through both UDP and TCP mocks.
- For signed runtime-policy checks, map slash/tool/subagent actions onto a synthetic namespace like `runtime/...`; it stays outside policy self-protection and gives stable paths for hashable authority decisions.
- Landing worker results with `jj restore --from <commit> <file>` kept dot merges exact and avoided stale workspace side-data.
- Replacing `git` shell-outs in `build.zig` with `jj log` made test runs work inside `jj workspace` siblings without fake `.git` hacks.
- For seeded `pbt` self-tests, snapshot the actual fixed-seed success stream and shrunk witness from the harness instead of guessing expected bytes.
- For borrowed replay/session events, add an owned path (`nextDup`/`dupe`) instead of relying on callers to remember arena lifetime rules.
- For DNS/network guards, keep address classification in one shared helper and compare `std.net.Address` values with `std.net.Address.eql`, not struct equality.
- For TUI `ask`, keep the tool thread on a waitable handoff and let the main loop answer through its existing `tui_input.Reader`; pausing the ESC watcher only while the main loop owns stdin preserves single-reader semantics and avoids editor/ask interleaving.
- Gate every bash entrypoint through one shared protected-command scanner; otherwise direct `!cmd` and tool `bash` drift and one becomes the bypass.
- For RFC 5424 UDP truncation, parse through the structured-data boundary and append truncation metadata there; trimming raw bytes blindly risks invalid frames and would miss the `sendRaw` audit path.
- Pulling the ad hoc blocked-stream provider out of the loop test and into `src/test/provider_mock.zig` made the cancel regression cheaper to reuse and gave `T7b` a real local provider harness instead of copy-pasted test scaffolding.
- A tiny one-shot local HTTP server under `src/test/http_mock.zig` is enough to unblock update/share/redirect testing; land the harness before trying to write higher-level E2E around it.
- Contract helpers added under `src/core/providers/contract.zig` are not automatically visible through `src/core/providers/mod.zig`; owned callers should import the contract directly unless the module surface is intentionally widened.
- When a test frees a companion `parts` buffer by deriving its size from `msgs.len`, any change that allows multi-part system messages must update that free path too or the debug allocator will catch a mismatched free/leak.
- Approval caches for privileged tool calls need the full raw arg payload plus session/location/policy binding; anything narrower silently broadens the grant surface.
- For shipped audit E2E, capture multiple collector frames, extract the syslog body back out, and verify the sealed chain from the collected payloads; that proves transport + redaction together instead of only unit-encoding them.
- For runtime control audit, route slash commands, RPC commands, and overlay selections through one shared helper with its own sequence counter; otherwise one UI path will bypass privileged audit again.
- For DLP-style text redaction, keep path/secret markers in shared lists and property-test both positive markers and plain-id negatives; otherwise detector growth turns into unreviewable `or` chains.
- For approval-cache properties, generate alternate session/hash strings inside the property so the invariant never collapses onto an accidental equal input.

### Did Not Work
- Assuming `execWithIo` exercises the live TUI loop was wrong. `runTui` gates overflow-retry and other live-turn behavior behind `isatty(STDIN_FILENO)`, so fixed-buffer tests only cover the non-TTY prompt path unless stdin/tty are injectable.
- Using synthetic policy paths under `.pz/runtime/...` for runtime actions was wrong because policy self-protection denies any `.pz` path before rule evaluation.
- Letting a worker validate in a workspace whose build still shells out to `git` created false failures. Fix the build once instead of faking `.git` per workspace.
- For raw string snapshots, writing only the body text is wrong. `ohsnap` expects the full typed shape like `[]u8` plus the value line.
- Escaping JSON quotes inside raw multiline `ohsnap` snapshots is wrong. After `\\`, the quotes are literal snapshot content.
- Putting `<!update>` anywhere but the first snapshot line does not work; `ohsnap` will keep failing instead of rewriting the snapshot.
- Using `<!update>` inside tests that temporarily `chdir` with `CwdGuard` is wrong. `ohsnap` resolves the module root from the current working directory, so rewrite mode can fail with `FileNotFound`; patch the snapshot text by hand in those tests.
- Exposing Zig stdlib private error sets (for example `std.net.GetAddressListError`) from repo APIs is a dead end. Map them at the boundary.
- Treating `std.net.Stream.writer` like the old zero-arg API caused wasted compile/debug churn. In Zig 0.15 it requires a caller-supplied buffer; direct `std.posix.write` is often simpler in tiny test servers.
- Leaving temporary `std.debug.print` probes in inherited code polluted targeted test runs and risks shipping noise. Strip them before final validation, not after.

## Session Notes (2026-03-10)

### Worked Well
- Keep a repo-local `docs/zig.md` copied from `~/.agents/docs/zig.md` and point `AGENTS.md` at it so every agent works from the same Zig 0.15 rules inside the repo.
- Enforce `ohsnap` for struct/multi-field assertions and `joelreymont/zcheck` for property tests in the task definition before parallel work starts; that prevents workers from drifting into field-by-field test rewrites.
- For parallel dot execution, assign one `jj workspace` per agent, give each worker explicit file ownership, and merge their work back only after the tracks stabilize. Reuse and close the live agent pool instead of over-spawning threads.
- Keep routine Zig API knowledge in `docs/zig.md` so normal work does not require spelunking Zig std/source.

### Did Not Work
- Leaving Zig rules only in `~/.agents/docs/zig.md` made the repo instructions incomplete. Do not rely on off-repo paths when the project expects durable, shared guidance.
- Spawning fresh subagents without first reclaiming finished threads hit the agent limit and stalled review rounds. Reuse or close agents before launching more.
- Looking at Zig std/source for normal API recall wasted time. Default to `docs/zig.md` and only read source when truly blocked.

## Session Notes (2026-02-22)

### Worked Well
- Running pi and pz in parallel tmux sessions (100x50) with `tmux capture-pane -p -S -500` gives exact terminal output for side-by-side parity comparison. Captures must happen while TUI is running since pz uses alternate screen buffer.
- Formatting tool calls as `$ cmd args` (parsing JSON args to extract command/path) matches pi's display and is much more readable than raw `[tool name#id]` format.
- Collapsing long tool output with `... (N earlier lines, ctrl+o to expand)` keeps the transcript compact without losing information.
- Suppressing usage/stop protocol events from transcript (handling them only in panels/status bar) eliminates visual noise that pi doesn't show.
- Using `pushAnsi()` with span-based coloring for tool results preserves ANSI colors from tool output (e.g., colored grep results) while keeping the frame-buffer rendering clean.
- Adding `eofReader()` test helper (returns 0 bytes = EOF) replaced all `null` input readers in runtime tests, preventing them from blocking on real stdin in non-TTY mode.

### Did Not Work
- Passing `null` for input reader in runtime tests caused real stdin reads in non-TTY mode, hanging tests indefinitely. Always use an explicit EOF reader.
- Early `return` after processing `-p` prompt caused pz to exit immediately after the first response instead of staying in TUI mode like pi. The prompt path must fall through to the input loop.
- Using `frame.Color.eql` directly on `vscreen.Color` types in fixture tests caused type mismatch. Must use VScreen's own `expectFg`/`expectBg` methods.
- Variable name `count` in `pushToolResult` shadowed `Transcript.count()` method. Zig treats method names as field access, so local variables must not shadow struct method names.
- Zig 0.15's `std.Io.AnyReader` (DeprecatedReader) is a flat struct with `context: *const anyopaque` and `readFn`, not a vtable-based interface. Constructing it requires `.{ .context = undefined, .readFn = &S.read }`.

## Architecture & Design

### TUI parity approach
Compare against pi by running both with identical prompts and capturing terminal output. Track specific gaps (status bar fields, startup sections, transcript formatting) as discrete tasks. Fix the most visually impactful differences first.

### Transcript block kinds control visibility
The `Kind` enum (text, thinking, tool, err, meta) determines per-block filtering via `show_tools` and `show_thinking` flags. Tool display and thinking display are independent toggles. Thinking defaults to visible (matching pi), toggled with ctrl+t.

### Status bar accumulates across turns
Usage stats (in/out tokens, cache R/W, cost) come from provider usage events and accumulate in `Panels.usage`. The status bar renders these on each frame.

### Cost calculation uses integer micents
Cost is tracked in micents (1/100000 of a dollar) to avoid floating point. Rates are stored in cents/MTok. Formula: `tokens * rate_cents / 1000`. Model tier detected by substring match ("opus", "haiku", default sonnet). Displayed as `$N.NNN`.

### Prompt caching needs minimum token count
Anthropic requires ~1024 tokens in a cached block before it actually caches. Short system prompts won't trigger caching. `cache_control: {"type": "ephemeral"}` is set on the last system text block. R/W tokens show in status bar when >0.

### OAuth = subscription
Auth type from `~/.pi/agent/auth.json` determines subscription status. OAuth users get `(sub)` indicator in status bar. API key users don't. Detected via `Client.isSub()` and passed through `runTui()` as bool.

### Skills discovery is simple glob
`~/.claude/skills/*/SKILL.md` — iterate dirs, check file exists, sort for stable display. Shown in `[Skills]` startup section matching pi.

### jj bookmark for branch display
Pi shows git branch in footer, but jj repos have detached HEAD. Use `jj log --no-graph -r @ -T bookmarks` to get the jj bookmark name. Strip trailing `*` (dirty indicator). Fall back to git branch, then `detached`.

### TurnCtx eliminates parameter sprawl
`runTuiTurn` had 12+ params passed from 7 call sites. Replaced with `TurnCtx` struct holding stable loop state (alloc, provider, store, tools_rt ptr, mode, max_turns). Per-turn variables (sid, prompt, model, opts) passed via `TurnOpts`. Store `*tools.builtin.Runtime` (pointer) not `tools.Registry` (value) so `/tools` changes are visible.

### Overlay composites on frame buffer
Model selector overlay renders directly onto the frame buffer after normal TUI content, before `rnd.render()`. Key interception happens before `ui.onKey()` — when overlay is open, up/down/enter/esc are handled by overlay, not editor. Box-drawing chars (┌┐└┘│─) make clean borders.

### ESC cancellation needs raw mode + dedicated thread
Detecting ESC during streaming requires a dedicated InputWatcher thread (mirrors pi's CancellableLoader + AbortController pattern). The thread uses `poll()` with 100ms timeout + `read()` on stdin, setting an atomic bool when ESC (0x1b) is received. Critical: raw mode (`enableRaw`) MUST be set before starting the thread — in canonical mode, `poll()` POLLIN only fires on complete lines, so bare ESC never triggers it. The `enableRaw` call was moved before the `-p` prompt path for this reason. Non-blocking approaches (`fcntl O_NONBLOCK`, inline `pollCancel` in push callback) failed on macOS due to Zig's `read()` wrapper returning `WouldBlock` even when `std.c.read()` returns 0.

## Session Notes (2026-03-15)

### Formal Verification

#### TLA+ Lessons
- State space explodes with `SUBSET` — use fixed ownership sets, not `SUBSET Files`
- `Reset` with fresh budget creates infinite loops — bound with `MaxRounds`
- Terminal states need `CHECK_DEADLOCK FALSE` in cfg
- TLC runs natively on ARM via `tla2tools.jar` + homebrew openjdk (no Rosetta)
- `.lake/` and TLC `states/` dirs must be gitignored with `**/` prefix, not path-specific

#### Lean Lessons
- `bv_decide` can't unfold `def` with `~~~` (complement) — use literal hex values or `@[reducible]`
- `bv_decide` can't handle variable `Fin` indices into `BitVec` — use concrete positions
- `lake build` needs `lake update` first when adding dependencies
- If `.lake/packages/` has corrupt git clones, `rm -rf .lake && lake update` is the only fix
- Mathlib isn't needed for `bv_decide` (it's in `Std.Tactic.BVDecide`) — avoid mathlib for bitvector-only proofs
- Adversarial review of proof PLANS finds real code bugs (3 this session: CmdCache TTL, timing oracle, bash fail-open)
- The review process for writing proofs is as valuable as the proofs themselves — modeling forces you to read the code carefully

### Do More
- Review proof plans adversarially before writing proofs — the code-model gap analysis catches bugs
- Run `std.mem.eql` audit across all crypto/security comparisons — it's never constant-time
- Always gitignore generated artifacts with `**/` glob, not path-specific entries
- Benchmark episodes at 1M context before implementing — may not be needed

### Do Not Do
- Don't move directories while agents are writing to them — files land in wrong location
- Don't assume `generateSummary` can be reused for different output shapes — verify the actual struct
- Don't use `tool_result` events for non-tool data — Anthropic API validates tool_use pairing
- Don't claim proofs verify "existing code" when they model planned code — label clearly

## Session continuation (2026-10-20)

- Verify the actual checkout and compiler. This pz continuation uses native ARM64 Zig0.17.0; PATH's0.16 and the older pi-zig repo are different environments.
- Keep complete durable entries separate from the selected model projection. Fork/compaction/Undo must retain unselected branches and unknown plugin fields.
- Prepare document, transcript, editor and provider settings before publishing a cursor or session ID. Bind cancellation to the stable provider route, including clients created after startup; derive authentication behavior for each turn.
- Exercise multi-image and UI initialization/resize failure cleanup. A replacement allocation must succeed before freeing its previous owner.
- Native file reads can vary allocation counts. Use a bounded failure-index sweep with leak/state checks where deterministic allocation-count helpers are inappropriate.
- Hidden Windows subprocesses need stdin=DEVNULL for headless probes. An inherited terminal can accidentally activate the TUI. Keep tty:true/login:false for the outer Codex command runner on this host.
- A Windows pipe pair is not a console. Use real ConPTY for keyboard flows. Console record counts include resize/key-up events; they do not guarantee ReadFile will return characters.
- Cancellation scanning must preserve incomplete paste and escape sequences. POSIX poll flags differ from WSAPoll flags.
- Verify complete slash commands through the keyboard: a parser/unit test cannot detect a command picker consuming Enter instead of submitting.
- Reject session/output aliases before export and publish atomically. Carry physical entry lines through projection errors, not just JSON parser errors.

## Profile consumer qualification (2026-10-21)

### Do More

- Prepare one resource snapshot for slash commands and the actual skill tool; clone every cache field into explicit session ownership. A non-null empty cache must prevent implicit home rediscovery.
- Test reload through actual dispatch after valid edits, invalid UTF-8, bounded-read failure and denied directory access. Prepare both replacement consumers before retiring either old owner; retain deliberate removal and missing-root controls.
- Follow transaction errors into dependencies. A correct publisher cannot roll back an error that a loader silently converts to absence.
- Match product binaries to immutable source manifests and hashes. Test the new executable through a provider tool call and its subsequent tool-result request, and use persistent ConPTY keyboard flows for reload recovery.

### Do Not Do

- Do not reinterpret a fixture identity mismatch or compiler failure as behavioral RED. Skill collisions use directory identity; isolate project discovery before judging precedence.
- Do not weaken allocation assertions to silence nondeterministic remap counts. Stabilize only the test allocator's resize behavior and preserve induced-error and byte-balance checks.
- Do not infer RPC reload support from TUI reload support, or infer complete plugin parity from profile discovery and a passing transport bridge.

## Selected profile qualification (2026-10-21)

### Do More

- Pin worker handoffs to immutable jj revisions and move the integrator to a child before more edits. Snapshotting a mutable parent can otherwise rebase a reviewed worker unexpectedly. Verify full 40-character IDs and source hashes independently.
- Exercise buffered RPC output with stdin still open. Flush each command and provider-event JSON line before waiting for the next request; test flush errors as well as final process output.
- Keep selected model catalogs and their prepared provider route in one snapshot. Prepare replacement state, cycle and picker registries completely before publishing; allocation failures must preserve the old state.
- Test real Windows byte-lock contention before destructive truncation. NtSetInformationFile EndOfFile can truncate despite another process's byte lock, so obtain the requested lock first.
- Use actual ConPTY for keyboard tests and preserve its standard extended-startup flags. CREATE_NO_WINDOW breaks this host's HPCON output; hidden ordinary helpers still require CREATE_NO_WINDOW.
- Reuse the prepared skill list in startup UI. A second discovery pass can ignore no-skills, display resources the session cannot use, and reopen unrelated ancestor paths.
- Follow store ownership contracts through shutdown: native MCP trust and pin stores borrow their path strings. Keep those paths in session ownership until after manager deinit.

### Do Not Do

- Do not count All 0 tests as verification. Scoped runners must fail an empty selection and record the actual test count.
- Do not infer recursive glob semantics from a familiar spelling. Native policy paths match slash components; use a fixture that expresses the intended existing policy rather than broadening it to make a test pass.
- Do not infer timeout enforcement from a stored timeout_ms field. Use delayed response head, whole/dripping body and in-flight cancellation fixtures; distinguish the workflow deadline from unrestricted model generation.
- Do not assume a generic JSON parser validates a JSON-RPC reply's request ID or message type. Test those transport boundaries explicitly.
- Do not claim the latest source works from an older staged binary. Preserve per-build revision, source manifest and executable hash, then rerun product modes against the new artifact.

## Hub product integration (2026-10-21)

### Do More

- Follow random-byte wrappers into the pinned standard library. Zig 0.17 Io.random may fall back to weaker seed material; contracts requiring secure entropy must use randomSecure and propagate both entropy failure and cancellation before downstream effects.
- Exercise actual workflow request IDs in the built executable. A typed transport option is insufficient when the app handler never supplies it; keep model call IDs separate from fresh wire UUIDs.
- Derive error expectations from the actual dispatch path. Plan mode removes MCP tools from the registry, so an attempted hidden tool returns tool-not-found before reaching the later Plan guard. Retain both visibility and zero-wire assertions.
- Keep disposable Windows JJ project roots short. Long artifact paths can fail index-file creation before the product starts; keep reports in the artifact tree and fixtures in an independently owned short directory.

### Do Not Do

- Do not use a prefix filter when adjacent test families share that prefix. Include the test-name separator, for example `test.MW04C `, and inspect the complete selected names.
- Do not escape raw snapshot strings as JSON. The pinned pretty renderer wraps strings without JSON escaping; verify its output contract before correcting only the expected spelling.
- Do not run review-package path comparisons from an unrelated working directory. JJ diff paths are relative to the command workspace even when a repository path is supplied.
- Do not hold a cwd guard around a helper that acquires the same guard, or retain borrowed session-ID bytes across mutation. Keep ownership and guard lifetime visible at the actual app boundary.

## Windows activity binding (2026-10-22)

### Do More

- Finish every allocation before moving an ArenaAllocator into a returned owner. A return literal can copy the arena before a later field allocation grows it, losing ownership of the new block.
- Prove Windows sharing with actual operations in both orders. READ_ATTRIBUTES|SYNCHRONIZE file handles do not participate in normal sharing checks; a no-DELETE share mask alone does not pin their names. A short-lived READ_DATA pin participates, while foreign payload reads remain forbidden by the caller's implementation.
- Keep foreign config pins scoped to each check, then close them before publishing the loaded native owner. Test both rename refusal while held and Pi-style atomic replacement after release.
- Preflight ACL-denial fixtures through the real requested native open. Parent LIST_DIRECTORY can permit child attributes despite a leaf READ_ATTRIBUTES deny. Capture assertion errors, restore through a retained ACL handle, then propagate; never skip restoration on a failed assertion.
- Test against the pinned Zig standard library. Zig 0.17 enum reflection exposes field_names, and Windows Bool values require toBool rather than integer comparison.

### Do Not Do

- Do not weaken a sharing assertion before checking whether it exposed a production contract error. The metadata-only foreign pin failed the promised lifetime even though native read-file and directory pins worked.
- Do not infer selected tests from an import tree. Zig's lazy imports can leave a filtered wrapper with zero tests; use the actual module root and reject empty selections.
- Do not describe held metadata snapshots as durable queue authority. Private child creation, fresh exclusion checks around local queue phases, and runtime ownership still need their own integration and evidence.


## Exact saved-settings intent (2026-10-22)

### Do More

- Initialize an arena inside its final heap owner before obtaining an allocator. Keep opaque aliases pointing to that one owner and copy all retained request/context/reference bytes into its arena.
- Reject duplicate decoded JSON keys before handing a request to a map-based validator. Preserve numeric tokens and validate both complete value trees against explicit depth, value and byte budgets before any early equality return.
- Compare independently supplied selected and actual dispatch routes. Copying the selected route twice cannot establish the transport destination; pointer identity cannot prove a same-address reload generation.
- Test both sides of exact boundaries and constructor allocation failure. A mismatch must preserve the intent, exact success must burn it, and consume/retire must allocate nothing.

### Do Not Do

- Do not turn a pure single-use request object into a product authority claim. Actual app context, policy gates, retirement, callback restoration and joined-worker lifetime still need separate integration evidence.
- Do not treat running=false as proof that request borrows are gone. A worker can publish completion before its deferred cleanup; the app must collect and join before freeing shared owners or replacing borrowed state.
- Do not construct pinned Zig 0.17 JSON arrays by filling only items/capacity. The Managed array also owns allocator/stability fields; use fromOwnedSlice with the actual owning fixture allocator.


## Session Notes (2026-10-28 core qualification)

- Project public event fields explicitly while retaining internal dispatch state;
  cover both true and false carriers and native/Pi serialization paths.
- An allocation-sweep helper must propagate OOM before a dispatch sentinel. A
  fixed expected-error assertion can hide the real failure behind a test error.
- Real rg/fd fixtures need external owned scratch and both .git/.jj ancestry
  checks; changing production ignore flags to repair a fixture changes behavior.
- Keep a Stream.Reader backing buffer separate from its read destination. Ordered
  TCP bytes can arrive in one read; test coalesced readiness acknowledgements.
- Start dedicated IO test doubles from failing IO. Copying native callbacks with
  replacement userdata leaves callbacks that can misinterpret backend state.
- Bind test receipts to frozen source, manifest and executable hashes. Zero
  selected tests are a coverage failure, even if a wrapper calls them green.


## Session Notes (2026-10-28 Linux compiler qualification)

- Detect host OS at runtime; a field default may be evaluated at compile time.
- A value with a mutating destructor must retain mutable ownership.
- Classify platform-specific errors through a widened switch operand while
  propagating the original error; preserve unsupported-platform boundaries.
- Match complete shortcut rows in help tests; Alt+P is a suffix of Ctrl+Alt+P.
- Use neutral executable labels for Windows test runners. Installer-like names
  can trigger elevation heuristics before any test starts.

## Session Notes (2026-10-28 runtime and compaction evidence)

- Instantiate runtime OS detection in tests and pass its result through a real
  consumer; supplying an OS enum alone can leave the Linux uname branch unanalyzed.
- Read the pinned Zig API: Zig 0.17 `std.mem.span` rejects a uname array pointer;
  `std.mem.sliceTo(&uts.release, 0)` accepts it and preserves the runtime release check.
- Retain internal `pz.events` audit records in persisted sessions and preserve
  full branch anchors. Exclude only private records from logical compaction cut
  selection. Guard audit-only branches with no compactable context.
- Carry optional replay timestamps internally and fence stale assistant usage by
  preceding prefix time; preserve the original usage counters and public JSON shape.
- Keep small remote SSH receipts and source/compiler hashes separate from client
  transport failures; recover that evidence before classifying a build or test result.

## Session Notes (2026-10-28 final qualification controls)

- Carry expanded `@receipt` selections through every consumer. Dry-run the actual
  consumer with an empty redirected `RUNS`; reparsing the original spec can undo
  expansion performed before the redirect.
- Do not classify pinned Zig `NondeterministicMemoryUsage` as a leak or swallowed
  OOM: the callback succeeded without reaching its nominated failed allocation.
  Preserve the original RED when instrumentation passes; diagnostics can perturb
  the heap, and nonreproduction does not clear or locate the cause.
- Measure host memory, cgroup limits/headroom and tmpfs free space separately before
  scheduling work. A literal cgroup `max` provides no numeric limit in that file;
  do not infer 24 GiB capacity from it.

## Session Notes (2026-11-03 Windows Pi-profile TUI harness)

- A pipe pair is not a terminal: a Pi-profile run whose stdin or stdout is a
  pipe runs in print mode (P-55) and draws no TUI at all. A Windows test that
  drives the Pi TUI must use the ConPTY harness (`pty_conpty.zig`), whose
  child gets genuine console handles; the pipe harness cannot reach that
  surface, and the product rule stays as it is.
- A `wait_for` that times out silently hides the failure it hides: name the
  needle and print the screen that was there, so the next run of the same
  kind reads at once.

## Session Notes (2026-11-03 Windows path spellings and filtered builds)

- A path a package joins is spelled the way the host spells it: node's
  `path.join` and `path.resolve` answer with backslashes on Windows, and
  `std.fs.path.join`/`resolve` answer the same. A test that hard-codes the
  POSIX spelling of a joined path fails on Windows while the product is
  right; build the expectation with the host's own join, and take the
  working directory from the host (`iog.cwdAlloc`) rather than from a
  POSIX-shaped literal, because `resolve` and `join` only agree on a path
  that is already spelled the host's way.
- Zig's lazy imports decide what a filtered build contains: a file whose
  tests do not match the filter is never analyzed, so its tests are absent
  from that binary even though the whole suite runs them. A narrow filter
  can therefore select zero tests of a module (and a filter that matches
  nothing still runs the unnamed tests); the unfiltered suite is the only
  place a module's own tests are visible.
- A fixture that lives on a protected volume outside the repository is an
  environment, not a product: a host without the volume skips the tests
  that need it, with the reason printed once, instead of reporting a
  product failure. The rule is the same for every fixture of the row
  (`PZ_MW04_FIXTURE_ROOT` for the activity spool and the private identity,
  the protected volume for MW04D2).

## Session Notes (2026-11-03 Windows bmcp route)

- pz's environment lookup hands out a thread-local buffer on Windows, and the
  next lookup on the same thread overwrites it: two variables read in one
  expression are the same bytes, and a value longer than the kilobyte buffer
  reads as unset. A caller that needs a variable of its own copies it
  (`env.lookupOwned`); the BMCP route read `PZ_BMCP_DIR` and `PATH` that way
  and so looked for the bmcp binaries in the PATH value.
- A test double that spells its paths the POSIX way fails on Windows as soon
  as the product joins a path with the host's separator: the in-memory file
  system of `plugin_enable` has to treat a backslash as the separator it is.
- A binary the host runs as `name.exe` is looked up under that name: a test
  that creates `name` proves nothing on Windows, and a test that expects the
  command to end with `name` fails there too.

## Session Notes (2026-11-04 the Windows environment read, across pz)

- The bmcp fix was one call site of a hazard with three shapes: a borrowed
  read (a) is overwritten by the next read on the thread, (b) is unset when the
  value does not fit the read's kilobyte, and (c) must not be stored in a struct,
  a global or a return value. On POSIX none of the three is visible, so a green
  Linux suite says nothing about them. `P13`'s daemon read `MSTORE_BIN` in one
  struct-literal field and `PATH` in the next, which is shape (a) and (b): the
  daemon tried to spawn the PATH text.
- Do not fix a "long value" site by copying after the read: a value that did
  not fit was never handed out, so the copy cannot recover it. The read itself
  has to be owned (`env.lookupOwned`, `plugin.Env.getOwned`). Copying fixes
  (a) and (c) only.
- Let the scratch grow instead of refusing long values. `lookup`'s contract is
  "valid until the next read", so growing is allowed; keep the replaced buffer
  alive so a caller that broke the contract reads stale bytes (as documented)
  instead of freed memory. That one change made long provider keys, the azure
  deployment map and every `PATH` readable, without touching their call sites.
- `getenv` takes a comptime name, so its scratch can be per name
  (`fn getenvScratch(comptime key)` returning `&struct { threadlocal var
  scratch: Scratch = .{}; }.scratch`, instantiated per key). That closes shape
  (a) for free: `image.currentFacts` reads six names into one struct literal and
  `azureOptions` four, and both held only the last value on Windows.
- Make the hazard reproducible where the product cannot be: `plugin.WindowsEnv`
  copies every borrowed read into one kilobyte buffer and answers `getOwned`
  exactly, so a Linux test can fail on the same inputs Windows fails on. Sabotage
  the fix (return the borrowed value, drop `get_owned_fn`) and watch those tests
  fail before believing them.
- Two test-writing traps this session: a shell script records `$@`, so the
  recorded argv has no `argv[0]`; and a long `PATH` is many short entries, not
  one long one - a single 1500-byte entry makes `stat` panic with `NAMETOOLONG`
  in the debug build.

## Session Notes (2026-11-04 MCP approve in a Pi profile)

- `pz mcp approve` searched pz's native locations (`~/.pi/agent` and the
  project's `.pi`) while `add`, `list` and the run resolved the servers of
  `--pi-profile`: the same command family answered `UnknownServer` for a
  server it had just written and just listed. A command that names a server
  has to resolve it the way the run does; `approve` and `import-approvals`
  now take the same `loadPiServers` path as `list` whenever an agent
  directory is selected, and keep their own `-e` reader otherwise.
- A real-binary fixture whose profile is `~/.pi/agent` cannot see this class
  of bug: pz's native discovery reads exactly that file, so the test passes
  with the bug in place. Put the profile where `--pi-profile` has to name it
  (`home/profile` in `svcmcp_pi_run.zig`) and the fixture reproduces the
  report, `error: pz mcp failed: UnknownServer`, word for word.
- The trust record is the hash of the identity string of the server the run
  starts, so a test that checks an approval has to derive it from the same
  document (`config.parseDocument` + `config.trustRecord`) and look it up
  with `trust.Store.isApproved`; matching the text the command printed
  proves nothing about what the run reads.

## Session Notes (2026-11-04 a resolved models.json key is a secret)

- `models_json.providerConfigured` asked `resolveKey` whether a provider has a
  key and dropped the copy. On the arena `buildRegistryOpts` passes that is not
  a `testing.allocator` leak report, but it is the same bug: the key stays in
  the arena until the registry dies, once per provider per `configured_only`
  build (the model picker, `--list-models`, the model cycle). Both arms now
  release the copy with `freeResolvedKey` - wipe, then free.
- `std.mem.Allocator.free` fills the block with `undefined` (0xaa in a Debug
  build) *before* it calls the allocator's `free`, so a spy allocator can never
  see the zeros a wipe wrote. A "wiped before freed" test has to own the slice
  at the moment of the wipe (`wipeKey`); the boundary can only be asked whether
  the copy came back. Sabotage the fix (drop the `defer`) and both fire: the
  leak report and the spy's free count.
- `resolveKey` returns an owned copy in both arms, and a `command` arm's text is
  as secret as the key it prints. `providerKey`'s command temporaries,
  `auth_load`'s arena copy, `pi_auth.resolve`'s temporaries and
  `pi_auth.Resolved.deinit`, and the runtime's pi-spark key check now wipe
  before freeing. Ownership was already right there - only `providerConfigured`
  never freed.
- The `$VAR` form grows an `ArrayListUnmanaged` through the caller's allocator,
  so one resolution is several allocations; an allocation-failure sweep over it
  needs `no_grow.NoGrow` or it reports `NondeterministicMemoryUsage`.

## Session Notes (2026-11-04 the Windows spelling of the project trust store)

- Pi's trust store is JSON: `JSON.stringify` of one entry per canonical
  directory. A Windows path is full of `\`, which JSON escapes, so a store
  written with the raw separators does not parse -- and a store that does not
  parse is "not trusted", which makes the project invisible to `pz mcp list`
  and unknown to `pz mcp approve`. A test that writes the store by hand with
  `std.fmt` therefore passes on Linux and fails on Windows: write it with
  `std.json` (`mcp_cmd.trustStoreJson`), so the rule that a Windows path has
  to be escaped lives in one place.
- The drive letter is the one place where the OS and Node disagree about a
  Windows path: `std.fs.path.resolve` answers `C:\work` for `c:\work`, while
  Node's `path.resolve` keeps `c:\work`. Pi keys its trust store with Node's
  spelling, so pz has to look the store up with the drive letter of the cwd
  (`resolveTrustPath`), or a trusted project is missed on a Windows shell that
  spells the drive in lower case.
- To settle a Windows spelling question, compare the two resolvers instead of
  guessing: `path.win32.resolve` in node against `std.fs.path.resolve` in Zig.
  The separators, the trailing separator, `..` and a path longer than
  `MAX_PATH` agree; only the drive letter did not.

## Session Notes (2026-11-04 P20's three commands: /run, /prompt-workflow, /subagents-guide)

- Vendored markdown that a Zig module embeds has to live inside the module's
  root: `@embedFile` cannot reach `vendor/`, so the package's own guide files
  went to `src/app/subagents_guide/` with a `PROVENANCE.md` beside them. Take
  the bytes from the mirror with `git show <commit>:<path> > <file>`, so the
  vendored file is the package's file and not a retyped copy of it.
- `std.Io.Dir.iterate` needs the directory opened with `.iterate = true`:
  without it the handle cannot be read and the read panics with `BADF`
  ("File descriptor used after closed"), not with an error the caller can
  catch. `iog.cwd().openDir(iog.get(), path, .{ .iterate = true })` is the
  shape the rest of pz uses.
- `session/path.zig`'s `findSessionFileAlloc` answers the session file's *name*,
  not its path: join it with the session directory before reading it, or the
  read asserts that the path is absolute.
- `inline` is a Zig keyword: an enum field named after the package's
  `outputMode` value cannot be spelled `inline`. pz's `OutputMode` spells it
  `inline_answer` and says why.
- A child that pz starts over the RPC has one channel from its parent: its
  task. The package puts the output path and the skills in the child's *system
  prompt* and forks the parent's *session file*; pz's child takes its system
  prompt from its role file, so the same text rides in the task and a fork is
  the parent session's own messages. Say so in the parity record: the text and
  the order are the package's, the channel is pz's.

## Session Notes (2026-11-04 the Windows hang fixture of ssh_run is destructive)

- A confirmation a test does not answer is not a no-op. `ssh_run` asks through
  `ctx.ui.confirm` before a destructive remote command, and a run with no UI
  answers "no" - Pi's `noOpUIContext` (`core/extensions/runner.js:132-134`) - so
  the tool refuses *before* it starts the client. A test that hangs the client
  on purpose has to answer the question, or it never reaches the deadline or
  the abort it is testing: the two Windows failures were "Cancelled by user"
  where "timed out after 400 ms" and "Operation aborted" were expected.
- The destructive rule reads a `>` redirect as an overwrite unless the target
  is a POSIX null device (`/dev/null`, `/dev/stdout`, `/dev/stderr`,
  `/dev/fd/*`). The Windows hang fixture redirects the loop's output
  (`for /L %i in (1,1,2147483647) do @ver >nul`), and `nul` is not on that
  list, so the fixture command is destructive on Windows and harmless on POSIX
  (`while :; do :; done` has no redirect). A green Linux suite says nothing
  about it.
- Do not add `nul` to the innocuous targets to make the fixture pass: the
  remote host's OS is unknown to pz, and on a POSIX remote `>nul` creates a
  file named `nul`. The rule stays broad, and the test approves the question
  the way the other `ssh_run` test does (`FakeConfirm` with `answer = .yes`).

## Session Notes (2026-11-04 the environment of an MCP server)

- Look the rule up in the reference before keeping a "hardened" deviation from
  it. pz started a stdio MCP server with a 30-name allowlist of the parent
  environment, which read as deliberate; Pi 1.4.0 starts it with the whole
  parent environment
  (`.pi-ref/1.4.0/pi-mcp/dist/transports/stdio.js:75`), and the difference
  broke a real server: the owner's `bmcp-minimax` answers
  `No MiniMax API key configured` without `MINIMAX_API_KEY`. A rule that is
  "only the variables we name" needs the reference's line to say so.
- The SDK's `getDefaultEnvironment()` is not what the reference uses. The
  reference has its own transport, and the flag that would turn the
  inheritance off (`inheritEnv`) is never set: `grep` the whole reference for
  the flag before assuming an allowlist.
- A server that stands in for in-process code inherits the process
  environment, because that is what the code it replaces sees. pz's BMCP
  route replaces a Pi extension, so its server gets the whole environment,
  and the reason belongs in the comment that sets
  `ServerConfig.preapproved`.
- A rule about a child's environment needs a child that can report it. The
  `mcp-mock-server` fixture already had an `env` tool that answers the value
  of a named variable out of its own environment; the test was a real-binary
  Pi-mode run with the stub as `bmcp-minimax`, and it failed with
  `<unset>` before the fix. Check the fixture for the tool before writing a
  new one.
- A filter that selects nothing reports success. `-Dtest-filter=MCP-ENV`
  before the first `MCP-ENV` test existed ran zero tests and was green; the
  pass count in `--summary all` is the proof that a shard selected
  something.

## Session Notes (2026-11-04 the values of an MCP server definition)

- The moment of the resolution is part of the rule. Pi resolves the `env`
  values of a server definition when the transport is built, that is when
  the server connects (`extensions/mcp/runtime.js:51-71`), not when
  `mcp.json` is read: the loader only reads and validates the file
  (`extensions/mcp/config.js:106-118`). A port that resolves at load time
  freezes a value that Pi reads fresh at every start.
- One resolver, two spellings, and the second one is not a subset of the
  first. `models.json`'s `resolveKey` looked like the same rule, and it is
  not: an empty spec is a key there and an empty value here, and a
  `!command` runs argv without a shell there and in the shell here (Pi's
  `execSync`). Reuse a resolver only when the whole rule matches, not when
  the template syntax matches.
- The name rule decides what is a variable. `/^[A-Za-z_][A-Za-z0-9_]*$/`
  means there is no `${NAME:-default}` form: the text is left as it was
  written. A port that adds a default is a port that invents a feature.
- A value that cannot be resolved is a failure, not an empty string. Pi
  throws when a variable is unset and when a command fails
  (`core/resolve-config-value.js:199-218`), and the server does not start.
  The failure has to reach the caller as an error, because the manager
  records it as the reason the server is absent.
- The command runs in the same trust boundary as the `command` field next
  to it: both are the user's own program, run when the user starts the
  server. The bound is what is new — ten seconds, like Pi's `execSync`, read
  through the event loop so a command that prints nothing cannot hold the
  start-up.

## Session Notes (2026-11-04 the JPEG resize, PI140-B6)

- Run the reference before writing the rule down. Pi's comment in `image-resize-core.js` says "pick the
  smaller one" of PNG and JPEG; the loop takes the first candidate under the limit, PNG first. Pi pins
  `@silvia-odwyer/photon-node` 0.3.4 (700 KB on npm, a wasm and two small JS files), and `image-resize-core.js`
  runs in Node with a three-line `photon.js` shim. The oracle settled the order, the shrink steps, the
  EXIF behaviour and which files throw; reading the JS alone would have left the first one open.
- A vendored C decoder is lenient where the reference is strict. stb returns success on a marker it
  cannot process (`stb_image.h:3440`), so a JPEG with a header and no scan, or cut anywhere before its
  end marker, comes back as a grey picture; Photon (`jpeg-decoder` 0.3.1) throws on all of them, and
  Pi turns the throw into a refusal. A "corrupt JPEG" test that uses garbage bytes passes with any
  decoder; the test that matters is a header that parses and nothing behind it. It failed against the
  first implementation, and `image_jpeg.hasScanAndEnd` is what closed it.
- Do not leave a trapping UB sanitizer on vendored C. A shift or an overflow that stb's authors consider
  harmless would become a crash of the whole agent; `stbLib` sets `sanitize_c = .off` and says why.
- The test total of a filtered run is not the number of tests you wrote. `-Dtest-filter=B6-JPEG` reported 29
  for the 26 tests in `pi_image_jpeg_test.zig`: three unnamed `test { … }` blocks (`core.ext.io_test.test_0`,
  `test.helpers.test_0`, `core.jsjson.test_0`) run under every filter. Run the binary by hand
  (`.zig-cache/o/<hash>/test` prints each name) before quoting a count.
- The same pixels cost 20-30% fewer bytes in stb's JPEG than in Photon's at the same quality number
  (stb subsamples chroma 4:2:0 up to quality 90, which is probably most of it). The rule is the same, the rung that wins under a tight byte
  limit can differ by one. Say so in the row; do not patch the vendored header to hide it.

## Session Notes (2026-11-04 P20 part A: the commands with a keyboard)

- Read the package's handler before building a screen for a command whose
  name sounds like one. `/subagents-refine` is called an "overlay" in the
  worklist and is not a panel at all: it collects evidence, asks a child for
  a proposal and writes a file that every later child loads
  (`agent-refinements.js:464-568`). The first attempt modelled it as an
  editor with a text box; the whole port was the other thing.
- A run that executes in the calling thread cannot be handed to the
  background. `/subagents-detach` needed the child driven by a worker from
  the start and the tool call waiting for it, with one lock around the one
  thing the worker reads from the caller (the call's cancel source) so a
  returned call is never read. Decide who owns a long job before a control
  that moves it between owners is wanted.
- Edit a user's file by the line, not by a serializer that holds fewer
  fields than the file. The package rewrites a definition through
  `serializeAgent`; pz's reader keeps nine of the fields that function
  writes, so the same rewrite would delete the rest. Replace, remove or
  insert the one key the choice names and leave every other byte.
- A test helper named `processAlive` that sends `SIGKILL` answers "alive"
  and kills the process. A test that wants to see a child survive waits for
  the job to still be running; it does not ask the helper.
- A PTY `wait_for` that matches text the old frame already holds returns at
  once, so a snapshot taken right after a `resize` shows the old geometry.
  Sleep for the redraw, then snapshot.
- A value passed to `--append-system-prompt` is a path first, and a text
  longer than a file name is not a path: `openFile` answers `NameTooLong`,
  which the reader has to treat as "not a file" (Pi's `existsSync` does).
- In Zig 0.17 write a repeated string with `@splat` into an array, not with
  `"x" ** n`, in a test that needs a long value.
- Footer and detail text of a boxed panel is cut at the box, so a test of
  the whole row of hints needs a terminal wide enough for it; assert the
  prefix on a narrow one.


## Session Notes (2026-11-04 codemode loadout ownership)

- Finish allocations before copying an arena into a returned owner. In prepare,
  the final description was allocated after .arena = arena; a new node added by
  that allocation was absent from the returned copy and survived deinit.
- Use the smallest fixture that forces the ownership boundary. A large registry
  left spare arena capacity and the first draft passed on broken code. An active
  loadout over an empty registry leaves no arena node before the final render:
  both on and only deterministically leaked before the fix.
- Register inline module tests directly in src/tests.zig and verify the selected
  count. The first filtered run selected only two import tests and proved nothing.

## Session notes (2026-11-22, Windows input and the command center)

- Time individual key echoes through ConPTY. A transcript redraw benchmark misses the delay between a ready console and a socket poll.
- Paint the command center before indexing sessions. Measure cold storage with a real profile, and test Esc while the index is reading files.
- Verify a project switch with a shell command in a temporary destination project. A restored transcript alone cannot verify the working directory or the configuration that tools will use.
- Exercise bounded JSONL reads with a message starting exactly at the tail boundary as well as one split across it. Include multipart messages whose first text block is blank in session search fixtures.
- Compile the unfiltered suite on Windows ARM64 when importing DLL functions. A data-pointer declaration for a code address can compile on x64 and fail on ARM64. Exercise the typed call with a synthetic input.

- When a folder picker starts a fresh session, drop the original session ID, startup prompt and fork options. Check the destination working directory with a real tool, and confirm the original saved transcript is still intact.
- Check the first editable frame after a session switch as well as the saved files. A correct working directory is invisible if the composer never names it, and an old transcript can make a successful switch look like a failed one.
- After a fork, submit a turn and inspect both session files. When replay replaces a transcript, keep the renderer's line IDs unique across documents and check two histories with the same layout.
- Check title and footer again after the user's MCP servers initialize. A Windows child with redirected pipes can still share its parent's console, and a home-relative path needs backing storage through the footer draw.

## Windows input and private turns (2026-11-24)

- Measure steady keystrokes after the editor is idle, using a high-resolution timer. A startup sample also measures initialization and the observer's polling delay.
- Check the exact Unicode text received by a local provider, including the suffix of a large paste. During an unfinished paste, widen the terminal and complete a live turn to verify that both can redraw.

## Session discovery and MCP ownership (2026-11-24)

- Test the first command-center frame separately from the completed disk scan. Add a peer in a second project and change a saved title while the center is closed to exercise both live discovery and cache refresh.
- For same-folder New, verify distinct saved histories and record the backend PID before and after the switch. For cross-terminal reuse, close the terminal that started the backend first and issue another request from the survivor.

## Orphan tests and filtered runs (2026-12-02)

- Read the per-binary lines of `zig build test --summary all` before calling a file a test root. `run test success` without a count ran nothing: the binary built from main.zig collects no test.
- A filter prunes whole binaries. The PTY binary analyses only its matching tests, so a filtered run exercises one copy of an app test and hides compile errors everywhere else. Finish with the unfiltered suite.
- When registering tests that never ran, run each file's path as a filter, then time it: four tests of pi_json_test.zig cost 256 s on a 4-core host.
- Let a red test read new report fields without unwrapping, so red is a named failure and not a panic.
- Do not pass a directory through addOptionPath (the cache fails with IsDir), and b.pathFromRoot is gone in Zig 0.17. Tests run in the build root; use that.

## Swallowed errors and filtered evidence (2026-12-02, batch 2)

- After adding a test, check that the filtered run's `run test N` rose by one, or that the red run fails by the test's name. A filtered run finds a file's tests only when the comptime block of src/tests.zig names the file or a selected test reaches it: three red tests (bg.zig, job_journal.zig, path_guard.zig) passed in their red state because they never ran.
- Do not write Zig or Python source through a shell heredoc in the agent harness: it eats backslashes (`\\n` arrives as a newline, a multi-line string's `\\\\` as one backslash). Write the file with the file tool, or keep backslashes out of the heredoc.
- `mu.lock(io) catch {}` goes on without the lock and then releases the holder's. Take a short lock with `lockUncancelable`; pass the error on only where the lock is held across its owner's work and is the function's first step (`CwdGuard.enter`). src/test/lock_cancel.zig shows what a site does; src/test/lock_guard.zig keeps the pattern out.
- For a test that needs a call to block, hold the lock, run the call in an Io task, cancel it from a second thread and wait a bounded time. A call that waits is still waiting after any time, so a slow machine cannot turn a right call red.
- A red test may compile before its function exists behind `@hasDecl`, with a stand-in that does what the callers do today. Remove both in the green commit and say so.
- Write the expected snapshot before the run and read the diff when it differs: the name-only extension pass lists the profile's extension folder twice, which no reading of the call sites had shown.
- Bound every search printed into the session (`| head`, `| wc -l`). `CwdGuard.enter(` has some 300 callers.
- A `std.testing.FailingAllocator` that has failed once fails every later allocation too. To test that the next append works, go on with another allocator.
- A source check for `x = version` also finds the declaration of the constant that replaces it. Anchor the needle to the form the sites have (the leading dot of a field), and read what a failing check lists before touching code.
- Copy patch file names from the output of `git format-patch`; it cuts them at 52 characters. A typed name stopped a remote sequence, and the full run behind it never started.
- Windows PowerShell 5.1: a function that returns one CimInstance hands back a bare object without `Count`. Wrap the call in `@()`, and test a refusal that depends on it with a real process, not a stand-in for the check.
- `git archive` applies `core.autocrlf`. Make the archive with `-c core.autocrlf=false` on the sending and on the checking side, or the two sha256 values differ.
- Scripts under tools/ carry their own tests (`test_drift.py`, `test_gate.py`, `test_install.py`): fake harnesses, a fake hub on 127.0.0.1, cmd files standing in for pz. Run them before changing a script; they start no real pz.
- Before writing that something cannot be told apart, read how the library reports it. A commit said a failed pipe read could not be told from the end of the stream without a list per platform; std names the end `error.EndOfStream` everywhere, and the swallowed read errors cost a second commit pair and a second gate.
- A red full gate at the end of a batch is a finding until the trace says otherwise. The crash at 59c387c was in a test the batch did not touch: provider names were handed out after the auth.json they are slices of was freed, code older than the batch. The read stayed quiet while the test allocator still had that memory mapped, and faulted once it gave the bucket back; the commit that flipped it (a553259, found by running one filter at five older commits) only made the command line allocate less before the listing. No filter the batch ran named that test; only the full run did.
- A list of names taken out of an arena-owned file is a borrow. Return it together with its owner, or copy the names; `defer file.deinit()` next to `return names` is the mistake to look for.
- Zig's test summary counts more than `failed`: `crashed` and `leaked` appear the same way. A script that reads only two words gives the wrong reason for a red run.

## MCP lazy start (2026-12-03, batch 3)

- When a list the tool registry borrows text from can be replaced while the registry lives (a cached listing replaced by the live one), retire the old list until deinit and bump a generation the registry compares; freeing it leaves the registry pointing into freed memory.
- A state that more than one thread may leave (idle to pending: parallel tool batches run on threads) moves with a compare-and-swap. MCP-LAZY-2b fires four calls at once and counts the processes.
- A recording must never mint trust. The cached listing goes through the same filter as a live one but never pins and never asks the gate, so an edited cache file cannot create a pin; a pin mismatch in the cache sends the server back to a live start, where the existing quarantine decides.
- Count processes in a test with a file per start (`mcp_mock_server --starts <dir>`, exclusive create), not with a process list: it works the same on Windows, Linux and under ConPTY, and survives the process exiting.
- `std.testing.checkAllAllocationFailures` accepts only `error.OutOfMemory`. Code that writes through `std.Io.Writer.Allocating` reports a failed allocation as `error.WriteFailed`; sweep with your own `FailingAllocator` loop, and keep the test's setup structures (stores, fixtures) on the allocator that does not fail, or the sweep tests the setup.
- `tools.Result.final.failed.msg` has no owner. Text a handler built in its per-call arena is freed when the call returns; put the message in the result's own output chunk. The testing allocator poisons freed bytes, so a snapshot of the message after the call catches it (MCP-RES-MSG).
- The harness collapses `\\` to `\` even inside a quoted heredoc (a single `\"` survives), so a Zig multi-line string appended with `cat >> <<'EOF'` breaks. The rule from batch 2 stands; it was broken twice more here.
- The Write tool refuses a file not read in this session. A sync that runs in the same message ships the old file: read each tool result before the next remote step. One red run here tested the final cache module instead of the stub.
- Build a red commit by script: base file plus the test blocks cut from the final file, then stubs applied as asserted single-occurrence replacements, with the final files kept in a folder to restore. Run the red filter again at the committed red tree, not only at the working copy.
- A red test that indexes a list panics in red instead of failing by name. Check the length first (MCP-LAZY-4 aborted in the first red run).
- A lock fd a script holds is inherited by everything it starts (zig build, the test binary, the MCP stub servers). A leftover child kept `flock` held and the next three filtered runs reported BUSY. Close the fd for the child (`9>&-`) and wait with `flock -w`, not `-n`.
- Read the code path before putting a number in a commit message. The green commit says the first call waits "the server's start timeout"; it waits at most 10 s (`default_startup_wait_ms`), as docs/mcp.md says.
- `CREATE_NO_WINDOW` (stdio children, and `0x08080400` for shared hosts) still gives each process a hidden console host. Lazy start cuts console hosts only by cutting processes; a session that starts several servers still pays one per process.
- A PTY or run-level test that starts pz inside the checkout (`.zig-cache/tmp/...`) sends the repository's own AGENTS.md and CLAUDE.md in its system prompt. A docs-only commit to those files changed what UXR2-32 sent and turned it red at every later commit; it was not gated. Gate a commit that touches AGENTS.md or CLAUDE.md like code.
- A stub that keeps a request in a fixed buffer must refuse one that does not fit, never cut it: the cut hid the steered text and the test blamed steering. Before calling a red test a flake, run it alone at the base commit, then print what the stub saw.
- Count a gate's new tests per binary. A test in an app or core file (runtime.zig, config.zig, manager.zig) runs in both binaries of a full run, because the PTY binary compiles the files its tests import; a filtered run shows only one copy. Batch 3 added 22 tests and the Linux count rose by 25: 21 in the unit binary, 4 in the PTY binary (MCP-LAZY-PTY plus the copies of MCP-LAZY-CFG, -UI and -14). On Windows the PTY binary rose by 67: `pty_mcp_lazy_test.zig` imports `core/mcp/config.zig` and `core/mcp/trust.zig` by path, which brought their 59 and 7 tests into a binary that had not compiled them before. The comment at the top of src/tests_pty.zig says a file reached through another file's `@import` keeps its tests; for a path import it does not.
- To list what a test binary holds, and in what order, run the built `test.exe` directly without `--listen=-`: the repository's runner prints `i/N <name>...OK|SKIP|FAIL` per test (`PZ_TEST_ONLY=<text>` narrows it). A second `zig build test` in the same tree can replay cached run steps (a filtered IR8-HOST rerun reported `rc=0 secs=0`); use a fresh tree folder for a fresh gate.
- A Windows full run can stall in a test with no CPU and no children. Check the test binary's CPU time twice a few minutes apart to tell a stall from a slow test. Do not name the test from the newest `.zig-cache/tmp` directory: here it was a mstore fixture an earlier test left behind, and the stuck test (`http mock reads a body longer than its capture before it answers`, code the batch did not touch) makes no directory. buildbox has no debugger for a stack. Stop the stuck `test.exe`: the build runner starts the binary again for the remaining tests, and the summary names the stopped test (`exited with code 255`).
- buildbox is shared: other scheduled tasks and remote sessions run while a gate runs. When a timing test fails in a gate and passes alone, list the tasks that ran in the window (`Get-ScheduledTaskInfo` LastRunTime) before suspecting the change. Two IR8-HOST failures at 1d98253 were fixed sleeps in ir8_host_kit.zig (500 ms after Esc before the `after_settings` snapshot; the conhost `after-exit` snapshot must attach within the batch's `ping -n 4` window), and AttachConsole's 87 meant the cmd.exe it was given had already exited.
- ssh to buildbox from Git Bash writes a file named `NUL` into the working directory: the `Match ... exec "... >NUL"` line of ~/.ssh/config runs under a shell where NUL is an ordinary name. Remove it after the last buildbox call and never stage it.
- Review round (fresh-context verifier). In a loop that fills a slice behind a `filled` counter, store the element and count it only after the last step of the iteration that can fail. Per-iteration errdefers plus an outer errdefer over `[0..filled]` free the same copy twice otherwise. Sweep every parser of pz's own files with a `FailingAllocator` loop; the batch had swept `publishTools` but not `Store.load`.
- `std.Io.Writer.Allocating` reports a failed allocation as `WriteFailed`. Map it to `OutOfMemory` where the result leaves a writer (`tool_cache.toolHash`), or a caller that treats any other error as bad data calls an out-of-memory load a damaged file.
- A hash over a record's items does not cover the record. The tool hashes left the instructions, which reach the system prompt, unchecked; hash the whole entry. Say what such a hash is for: it finds damage. Anyone who can write the file can write the hash.
- A lazy action must not run for a request that will be refused. Answer everything the declared state can answer (unknown, switched off, denied) before starting a process, and carry the operator's answer into the later step instead of asking twice.
- Every path that gives back a count whose last give-back does work goes through the one function that does it. A bare `fetchSub` in the "nothing to do" path skipped the cache save. The property is testable without threads: make the work pending, then make the no-op path the last to settle (MCP-LAZY-19).
- Hold a lock that readers on a hot path take (the status row, the registry rebuild) only to copy. Do file I/O after it, with a separate mutex keeping writers in order.
- std.json parses an enum from its integer as readily as from its name. A setting that is a name needs a `jsonParse` that goes through `innerParse([]const u8, ...)`.
- Write docs claims from the code, not the intent. "The cache never weakens the approval" and "refreshes after its executable is updated" each said more than the code did. A verifier with fresh context found both.

## Startup juice and fixes (2026-12-04, batch 4)

- Grep the PTY readiness needles before changing startup text. 63 waits key on `@path` (a row of the native hotkey panel) and dozens of Pi-profile ones on `startup help`; the summary startup keeps both strings on purpose (`@path to attach a file · /startup ...` natively, `Type /startup to show full startup help ...` with a profile).
- The transcript does not count an empty last row (`wrap.zig` stops after the last newline), and an empty block (`styledText("")`) has no rows and no gap at all: the old panel's "blank lines" never drew anything. A block that animates must keep its last row drawn in every frame, or its height changes mid-intro and everything below moves. Count rows by rendering (vscreen), not by reading the calls.
- One block per panel: `pushAnsiText` per hotkey row gave every row a gap row, so the native startup's 24-row panel took 48 rows. `/startup` pushes its keys as one block, last, so they stay on screen after the auto-scroll.
- A PTY `wait_for` sees only rows that were drawn. Output that scrolls past the screen within one frame never reaches the plain stream; wait for the tail of the output.
- The posix PTY harness's terminal is `initial_cols` x `initial_rows` (120x40), whatever `COLUMNS`/`LINES` say, and `textGrid` rows are trimmed: take the width from those variables, not from a row.
- Zig 0.17: `**` is gone (`" " ** 28` is a parse error that says "binary operator '*' has whitespace on one side"); use `@splat`. `std.Build` has no `args`; give a run step its input with `b.option`. A function parameter may not share a name with a method of its struct (`cells`).
- Centre a block art as a box: every row starts in the box's column and only the top row (the full-width one) is centred by its ink. A test that centres every row by its own ink fails on any art with an indent.
- The harness collapses `\\` to `\` in a Python heredoc too, and Python then reads `"\n"` as a newline: three edits of runtime.zig came out with raw newlines in string literals. Write every script that carries Zig text with the file tool, and use the Edit tool for one-line Zig changes with backslashes.
- A second agent on the same build host halves the build throughput: a cross-compiled Windows test binary held the shared lock for minutes at 3.9 GB RSS. Queue a batch of filters per run, and poll with waits under three minutes (the tool backgrounds anything longer).
- Killing a run script that waits on `flock` can leave its `zig build` child running without the lock. Kill the child too, or let the run finish.
- Build a red commit for a UX change by script from the final files: the same new names, with stand-in bodies that do what the old code did (old crest left-aligned below the details, old full lists, no summary, warnings on stderr). Run the red filters at the committed red tree.
- From the Part B lane (batch 4): after the last give-back of a count, check for work that arrived meanwhile (an n->n-1 swap that succeeds on the value it read does not prove nothing happened in between: MCP-LAZY-20). Test a race window with a hook that exists only in tests (`test_hooks: if (builtin.is_test) ?*const TestHooks else void`). Retry a failing write only after new input, and log each distinct error once. A mock's stop flag must not decide whether a request is served; tell the wake-up connection apart by what it carries. A lock guard that reads one line misses `catch return null`, `return .{}` and multi-line handlers (13 sites in subagents.zig). `zig build check` does not compile the PTY binary: compile Windows-only PTY code with `zig build test -Dtarget=<windows target> -Dtest-filter=<name>` and read the compile lines. test_gate.py's ps1 cases skip without pwsh; do not count them as verified on Linux.
- Pi's regular layout keeps rows that scrolled off in the terminal's scrollback, and `MainScreen` answers a change to one of them with a full replay that clears the screen and the scrollback (`full_redraws`). Anything that redraws a block in place (an intro, a spinner in an old block) must stop once the block's first row is off screen, and must settle while it is still on screen when the next frame would push it off. Count `full_redraws` in the test.
- A compact startup keeps rows on screen that the old long one scrolled away. W1-E had passed only because the stale model in the header had scrolled off; with the summary it was in plain view after Ctrl+P. A line that stays on screen must not name state a keystroke can change.
- PTY tests inherit the environment of the build runner, and in the gate something in it closes the crest's gate: W1-E's pz started without the crest, while B4-START, which removes `NO_COLOR` and `PZ_NO_ANIM` itself, had it. A test of the crest must clear the gates; a test of anything else must pass both with and without the crest.
- A fixed colour that looks right on a dark terminal is invisible on a light one: take text colours from the theme (accent, muted, dim) and fade only when the target is RGB.
- A fresh-context review of each part found real regressions the filters missed (scrollback clears in the regular layout, a light theme, the medium crest on 18-23 rows, `pz /startup`, warnings without a terminal). Run it before the full gate, not after.
- The heredoc rule again: two more Python heredocs turned `\x03` and `\n` into control characters inside Zig strings. `grep -c $'\x03'` and a search for a lone newline inside a string literal catch it; write the script with the file tool.
- From the Part B lane: a test that installs a hook or changes shared state after `callTool` and `waitSettled` must first join the threads that started servers; their settle may still be writing, and a hook on such a thread can deadlock on a lock it holds. `set -m` moves a background build into its own process group, so Ctrl-C no longer reaches it; such a script needs INT/TERM/HUP/EXIT traps that end the group. When no single text marks the frame a snapshot needs (a resize reflows the same lines), poll a predicate that asserts what the check reads (`wait_until`) instead of sleeping.
- Windows gate timeout (batch 4): no test was slow or hung; the machine was. In the gate window (12:38-14:08 buildbox time) everything ran 4 to 11 times slower than in batch 3's gate on the same box: QuickJS compiled in about 7 min (1 min then), pz.exe in about 11 min (1 min), the unit test binary in about 36 min (4-7 min); the unit tests reached test 1053 after 1052 s, where a direct run of the same binary is there at 222 s. The PTY binary, which mostly waits, still passed in 525 s (360 s directly). Afterwards the same work ran at batch 3's pace, directly and under `zig build` (the H0c tests: 123 s direct, 2 min under the build runner). The crest's intro was not it either: the 245-test PTY binary takes 360 s with it and 353 s with `PZ_NO_ANIM=1`. No log names the cause (no power or thermal event, no other task, no files written in the window); Defender real-time scanning and the Search indexer cover `C:\pz` (only `C:\tool-dev` is excluded) and SearchProtocolHost started with the gate. Compare step times with the last green gate before blaming a change, and run `C:\pz\b4\b4-sample.ps1` next to a gate: it logs the CPU's performance %, its frequency and the top CPU users every 30 s.
- A test binary run by hand on Windows needs stdin from an empty file: an inherited console makes the in-process TUI tests see a terminal and wait for keys forever (`runtime tui non-tty /resume` stalled at 0 CPU).
- `zig build --summary all` prints `failed command: ...` after every test step that wrote to stderr, passed or not; the step line and the Build Summary say whether it failed. The batch 4 gate's PTY binary had passed.
- buildbox's hourly runner-hygiene task deletes every `.zig-cache` under `C:\pz` nobody wrote for 60 minutes, so a gate's test binaries are gone an hour after it ends: copy them out, or rebuild, before investigating.
- ConPTY dump files are named by pid, and pids are reused: dumps from a later run overwrite the gate's, so their timestamps cannot rebuild the gate's timeline.
- The zig test runner's per-test lines in terminal mode (`i/N name...OK`) plus a timestamped tail are enough to find a slow test; filter failures with a case-sensitive `...FAIL`, because test names contain "failure".

## More juice and the live catalog (2026-12-05, batch 5)

- Ask the hub what it routes before deciding what pz sends. The hub's `resolveRequestedModel` splits a model at its first `/` and pins `<provider>/<rest>` when that provider serves `rest`; the working copy's `providers.json` writes hub01's ids with their provider (`hub01/qwen3.8-27b-nvfp4`), so pz's `<provider>/<id>` gave `hub01/hub01/...`, which the hub serves nothing for. An id that already starts with `<provider>/` is the lane as it is; limits records written either way still match (a hashed alias lookup, lanes only).
- `/api/router/providers` publishes `context_length` but not `max_output_tokens` for a lane (`/v1/models?fields=compact` has both). pz reads `max_output_tokens` and `default_output_tokens` from `models_detailed` when they are there; a live-only lane without a `model_limits.json` record otherwise gets the hub's context and the 1024 fallback output. A live detail replaces only the fallback, never a `models` record: the placeholder lanes' own limits must keep winning.
- A run that calls no model must not reach the network: `--list-models` reads the file and the cache only. Scope "one bounded fetch" to runs that call a Hub model (`provider == "hub"` or a `hub/` model), and to nothing else.
- Run-level tests of a hub contract belong in `hubcat_test.zig`: the real binary, a temporary `HUB_HOME`, and `http_mock.Server.initSeqOwned` with one response per request in order. A startup fetch is the first request, so the order itself is part of the assertion (`GET /api/router/providers`, then `POST /v1/chat/completions` naming the lane).
- A transaction that lives in the asker's stack frame must be unpublished before it is marked done. `finishAsk` cleared `ask_txn` after signalling, so a quick next ask at the same address could be cleared by the previous finish (ABA); and a wait that ended in `Canceled` returned with `ask_txn` still pointing into the dead frame. Withdraw it if unclaimed; if the UI claimed it, wait without cancellation until the UI marks it done. Test the cancel with `std.Io.concurrent(...).cancel()` from a helper thread, so the claimed case can prove the asker did not return early.
- `ohsnap` rewrites one `<!update>` snapshot per run: three snapshots in one test take three runs. Mark them, run the filter until nothing says `Updated`, then copy the file back from the build host.
- A light theme is the one whose message ground (`user_msg_bg`) is light: every theme sets it. Highlights that go toward white vanish on it; give the light palette deep tones (a violet gleam, darker stops, shadows toward a pale slate) and test that nothing the crest draws there is near-white.
- A Ui test that drives `openStartup` directly has no `ui.crest`: `runTui` attaches the controller. Attach it in the test before checking anything that goes through `Ui` (`followCrest`).
- A frame dump is the cheapest review of an animation: the plain-text pass of `crest-frames` showed a glow that filled the `p`'s counter for half the intro, which no test would flag. Look at the frames before calling the design done.
- The heredoc rule held again: a Python heredoc with a `'` in a Zig comment broke the shell quoting, and one with `\\` lost its backslashes. Every script that carries Zig text goes through the file tool.
- A fresh-context review found six real defects the filters passed: a background refresh that rebuilt the model lists under an open overlay and the editor's argument picker (use after free), a refresh that could never bring a missing model back, a turn error that named no model, a "required" check that disagreed with the model the load checked, a startup refresh that reached the hub for runs on other providers, and the double-prefix rule leaking to live ids (a live id is the provider's own upstream id). Review before the full gate, and give the reviewer the invariants, not the conclusion.
- Two flags that look alike are two flags: `Input.live_catalog` is Pi's parse with live semantics, which tests give the file catalog too; "this document is the hub's live catalog" is another fact (`from_hub`). Conflating them made every test fixture's file catalog "live" and broke the prefix rule only in tests.

## The verifier's findings (2026-12-05, batch 5b)

- A catalog refresh must not decide which model the run uses. Apply the new catalog to the lists, keep the selection, name a dropped model in one line, and let its next turn fail with the start's own line. Refusing the whole refresh left the lists stale and dropped the model later, silently.
- A reducer that copies `std.json.Value` subtrees copies whatever depth the sender chose, and `Stringify` asserts at 256 deep (an abort in Debug and ReleaseSafe). std.json's parser is iterative (a 100k-deep document parses), so the crash is in the writer. Bound the depth before parsing and build the output from typed fields, so nothing but strings, numbers and booleans survives.
- One merge rule per source: when live data lists a provider, its list replaces the file's whole. A per-id merge kept stale file lanes beside the live ones and made the double-prefix rule depend on which source an id came from.
- Fixtures must have the producer's real shape. The hub's `models_detailed` carries no output limits; a fixture that had them proved a limit pz never receives. Say in the test which behaviour comes from which source (a `model_limits.json` record, or the fallback).
- A crest row that follows the model can be on screen after the art above it has scrolled off. Follow when every row the change touches is on screen: compare the frames drawn for the old and the new names at the same `t`, row by row, above the first visible row.
- Data a background thread reads needs a lock even when the UI thread is its only writer: holding the refresh between turns does not cover web-access curator threads, which resolve Hub tokens whenever they run.
- A finished background refresh can be simulated in a unit test: set the outcome and `done`, spawn a no-op thread, and `poll` joins it.

## /resume freeze (2026-12-05, batch 5c)

- A list row needs a few facts off a file; never build it from the whole file. The `/resume` picker built each row from three full parses (the replay, the document for the count, the document for the folder), on the UI thread, before its first frame. On a synthetic copy of the owner's store (726 files, 615 MB in the current folder), both bef105b and f1823a4 drew no frame and grew about 1 GB every 43 s until they were killed. `core.session.listing` reads Pi's `buildSessionInfo` facts in 64 KiB chunks with `std.json.Scanner`. It stops a line at its `type` or `role` once the rest cannot change a fact, and holds fixed buffers only.
- The interactive run's allocator is an arena (`app.zig`: `session_arena`), so every `free` in the TUI is a no-op until the run ends. Any path that allocates in proportion to its input keeps all of it. Give work that scales with the user's data its own arena over the page allocator, so closing the screen gives the memory back (the `/resume` load does this). Count what the run's allocator still takes per pass: the selector's filter allocates on every publish, so publish only when rows were added, and spread publishes geometrically (pi's gap, or half the rows shown).
- Measure both suspects before choosing. The lead's two candidates were a whole-file parse (A) and a refresh held under the overlay that spins (B). Measured on both builds, with and without a stub hub, only (A) showed: the same RSS curve to within a second, one core busy, and the UI thread blocked so no loop pass ever ran. Reading `hubRefreshPoll` confirmed (B) cannot spin: it checks `hubRefreshReady` before it touches the outcome, it allocates nothing, and the loop waits 100 ms between passes.
- A slice-of-work design always involves the input reader's wait. Set `reader.wait_override_ms = 0` while a load has work and back to the default once it is done. Otherwise the loop either crawls (one slice per 100 ms) or spins. `loopWaitMs` keeps that decision in one place, and RESUME-WAIT holds it.
- A list that fills in while the user acts on it needs pi's two rules. First, a key acts on the row it was pressed on: keep the target (`session_target`, pi's `confirmingDeletePath`/`renameTargetPath`), not the cursor at Enter. Second, a cursor the user has moved stays on its session (`session_touched`, pi's `selectionTouched`). Without them, a fork that left the top row when its parent loaded made ctrl+d delete another session. The first green build shipped without either. A fresh-context review found it, and RESUME-TARGET and RESUME-TOUCH were red by name before the fix.
- A PTY bound means the old build fails by name. RESUME-PTY waits 5 s for `Resume Session` on an 80 MB folder. The old Debug binary never drew it, and the harness killed the child (`defer if (!succeeded) killChild(pid)`), so a red PTY run does not leave a parser eating the build host.
- When measuring through a raw PTY byte stream, do not wait for a header's final text. The renderer rewrites only the cells that change, so `◉ Current Folder` never arrives as one string, and measure.py waited out its 200 s timeouts while pz sat idle at 24 MB. Use the end of CPU use (`idle`) as the end of a load, or parse the stream into a screen the way the PTY harness does.
- Keep the generator to the target shape. The first synthetic corpus came out at 3.8 GB because one turn of a small session could hold a multi-megabyte tool result. Clamp every entry to what is left of the file's target.
- A counting test allocator must survive frees of memory it never saw. The selector frees rows it allocated before the counter was swapped in, and `live -= len` panicked with an integer overflow instead of failing the assertion. Saturate (`-|=`).
- On the build host as root, `tar xf -` of `.` gives the target directory the sender's owner, and git then refuses the worktree (`dubious ownership`). A chain of `&&` after that `git status` silently skipped the red run. Send file paths rather than `.`, use `--no-same-owner`, or `chown` afterwards.
- `pkill -f <pattern>` over ssh matches the remote `bash -c` running it and kills the session (exit 255). `pgrep -f` matches the measuring script whose arguments name the binary. Kill and inspect by PID.
- A short read means the end of the file. Ending the scan there saves one read per file, which is a third of the work for a folder of small sessions.
- The installer's models probe compares pz with Pi, so it must list pz the way Pi reads the profile. Since batch 5, pz merges its live-catalog cache. `--file-catalog` reads the hub's file alone (no cache, no fetch, no refresh). The probe lists pz with it, then lists pz again without it and reports what the live merge adds, drops and changes, as information. The drift rules did not change.


## Sessions and the command center (2026-12-06, batch 5d)

- Read what the code does before building what the brief names. The brief said the command center, `/sessions` and `/tree` read every file of the folder synchronously. The command center already reads the head and tail of each file (16 KiB) on a background thread and hands the rows over when done. `/tree`'s fold keys cannot be pressed: `ov_is_tree` is only ever set to false, and the `/tree` command opens the branch overlay of the current document, so `showTreeOverlay`, `treeFoldSelected` and the global tree are dead code in the interactive run (tests call them). The real synchronous readers were pz's own `/sessions` and `--resume` pickers (no Pi profile), which still called `listSessionRows`. Measure the surface the owner touches before moving anything. `/tree` is not on the sliced load because it is unreachable, which is a claim to prove: `ov_is_tree` is declared `false` (runtime.zig:7498) and assigned only `false` (:8034), so the fold keys (:8666, :8673), the label edit (:8719, :8745, :8909) and their `refreshTreeOverlay` calls (:8715, :8750) never run; `showTreeOverlay` (:27307) has no caller outside tests (:44417, :46735, :46777). `/tree` opens the branch overlay of the current document (`showBranchOverlay`), and a probe of it reads no folder (0.0 s CPU). The dead code is still synchronous; it is untouched, and deleting it is a cleanup, not a fix.
- A load that fills in while the user acts needs its cursor rules in the widget, not in one picker. The `/sessions` picker opens on the session the run is in, whenever that row arrives, until a key moves the cursor (`Overlay.up/down` mark the selection touched). Pi's selector keeps its own rule (the first row).
- A row that fails is still a row. An unreadable file keeps its id, titled `(unreadable) <id>`, and one line says how many failed and why; a folder that cannot be listed says so, and one that does not exist yet is an empty store (`FileNotFound` is the only error that is). Count the failures in the load, report once when it ends.
- Rows are drawn as text: copy UTF-8 into them. The scanner hands out bytes as the file wrote them; a torn write or a bit flip gives bytes a draw refuses. Replace them with U+FFFD where the row is built, not where the scanner reads.
- A scanner test for a chunk boundary must straddle every byte of the token, not one offset: the helper pads the header so the marker starts `chunk_len - k` bytes in, for each k in 1..len-1. The string, escape, surrogate pair, number and key cases all passed on the 5c scanner (`std.json.Scanner` is resumable inside a token), so the tests are the evidence, no fix was needed. The search cap was the finding: 4 KiB lost a word 9 KB into a message, so it is 16 KiB now (a folder of 2,400 sessions holds at most 40 MB of it, freed with the picker).
- `--file-catalog` and a missing home both mean the load read the file alone. State what the load did (`State.file_only`) and let the message say it; a message that names its sources must be built from facts of the run.
- The cost of resuming a big session was the file held and walked several times over, plus the tool results the screen never shows. `document.load` parses the file (the bytes, the arena copy, the parsed values, the re-serialized baseline per line), `importEvents` builds the events twice (a view, then owned copies) and the replay copies the tool outputs again into blocks. A 12 MB session of 1 MB tool results peaked at 50.8 MB (4x its size) in `restoreSessionIntoUi`. Pi's own tool results are cut at the tool, so Pi never meets this; pz's are not.
- Keep big tool output on disk and the document for the screen separate from the document for the model. `core.session.index` records each line's offset, length and kind (24 bytes per line, any line size, 64 KiB reads), `core.session.display.load` rebuilds the document from the file with every tool result line over 64 KiB cut to 8 KiB of its first text block and a note of the bytes left in the file, and the screen, the selection and the plan read that. The model's history is still read from the file by a turn. A session with no such line takes the old path unchanged (tests compare the imported events). Cut at a whole escape, character and surrogate pair, or the shortened line is not JSON.
- A line is read whole to be cut (`index.readLine`): the largest tool result line is the memory floor of a resume. A streaming cut (find the `content` value by offset, copy the prefix and suffix, read only the excerpt) removes it; batch 6's paged transcript will want the index and `readLine` as they are.
- Do not pass a backslash through the shell tool. `\\n` in a heredoc arrives as `\n`, then a Python string turns it into a newline inside a Zig literal. Four compile errors and an hour came from it. Zig or Python text with escapes goes through the file tool, or is built from `chr(92)`.
- `git update-index --cacheinfo` with a blob built from HEAD is the way to commit only the test half of a file that holds both a fix and its test; read the index (`git show :path`), not HEAD, when you edit the staged blob twice.
- `echo "rc=$?"` after a command substitution in the same string reports the substitution's status. Capture `rc=$?` on its own line.
- `pkill -f` over ssh killed the session again; it matches the shell that carries the pattern. List with `ps -eo pid,args | grep -v grep` and kill a PID.
- Numbers on the synthetic corpus (box, ReleaseSafe, 726 files in the current folder, `GIANT-158` = 165.8 MB with 218 tool results of 750 KB each = 164.7 MB of it): resuming `GIANT-158` took 99.0 s CPU and 2,249 MB before, 3.9 s and 106 MB after. The first fix alone (the screen's document) gave 50 s and 1,156 MB: a resume did two whole-document passes, each about 50 s and 1.1 GB. The second was not the view: `web_access_cmds.syncSession` replays the whole session on every session change to restore the web results (a few custom entries) through `SessionStore.replay`. Look for a second reader of the file before tuning the first; a profile of phases (marks with RSS between `load`, `import`, `replay`) found it in one run. After: the index takes 55 ms, the reduced copy 0.8 s (reading 166 MB), the parse 0.7 s, the events 0.2 s, and it happens twice (view, web restore).
- The picker's first frame: pz's own `/sessions` on the 726-file folder drew after 0.72 s (it read every file first) and draws after 0.02 s now; the whole load takes 0.83 s either way, and holds 18 MB instead of 13 MB (the 16 KiB search texts). The command center was already off the UI thread: 0.21 s, 13 MB. `/tree` opens the current document's branch overlay and reads no folder (0.0 s CPU).
- Review round (2026-12-06): a feature that adds a second entry point to an interface must be checked against every implementation of the interface. `SessionStore.replayView` defaulted to the whole replay, and the two stores that sit in front of the session store (the Hub activity capture, the watchdog) built their vtable with `Bind`, which has no view: the owner's default runs never took the view, and no test used a wrapper. `BindThrough` forwards the view to `inner`, and a test per wrapper replays a 300 KiB tool result and expects the short one.
- Read by the handle you indexed. `display.load` indexed by name and then opened the name again for the reads; pz publishes by rename, so a replacement between the two opens gave a document spliced from two files. Index and reads now go through one handle (`index.buildFile`, `display.loadFile`), which keeps reading the old inode after a rename-over. The test replaces the name after the open and expects the first file.
- State one torn-last-line rule and make both readers keep it. A last line with no newline is torn: `listing.Scan` never counts it (its facts are held until the newline, `ready`, and dropped as a bad line at the end of the file), `index.Line.torn` records it, and the session document refuses the file (`TornSessionLine`). The old scanner counted a torn tool result because it stopped at the role: a prefix is not a line. The header comment had said the opposite of the test beside it. What is left for B6-F1 is one read loop: `index.Builder` still has its own beside `listing.Scan`; the chunk size is shared (`index.chunk_len = listing.chunk_len`).
- A filtered run proves nothing about a test file its binary does not reach. `index.zig`, `display.zig`, `reader.zig` and `fs_store.zig` are in no list of `src/tests.zig`: the gate reaches them through the run's own imports, and a compile error in one surfaced 25 minutes after the filtered runs had passed (a filter that matches the name still printed "N passed", for other tests). Registering the four in `tests.zig` let a filter reach the red tests, and the unfiltered gate of that tree then failed three times with three different results: `thinking history live two-turn ... persists calls once` (a Memory-store test), `e2e text + thinking + text` (a TUI test) and a test binary that ended without a message after 6,900 tests. The first passes alone, none touches this batch's code, and the same tree without the registration was green (11,267 executed): the cause is not found. Count the delta of a gate against the tests you added (twice their number means two test roots reach them), and do not change the test roots in the commit whose gate you need.
- Say what is true about errors, and mark what is refused. The command center skipped a session file or a project folder the store refused (`AccessDenied`) without a word. It now counts them per scan, shows the id of a refused file marked `(unreadable)` in the folder on screen, and says one line when the numbers change. A file or folder that vanished between listing and read is gone, not refused, and stays unsaid. The test seam is a name the scan treats as denied: root on the build host ignores permissions.
- A hand-written check of an escape in a cut must walk forward. `safeCut` looked back six bytes for `\u`, so the text `\\ud83d` (an escaped backslash, then letters) lost a byte; the walk now remembers the high surrogate escape it consumed whole and holds back only that.
- The first prompt after a resume still replays the whole file (`loop.zig` `store.replay`, then `ReplayReader.init`: parse, validate and import the whole document), so the cost of a very large session moved from the resume to the first turn; it did not go away, and it is worse than the resume was. Measured on box (ReleaseSafe, `GIANT-158` = 165.8 MB, `pz --session <file>` and one prompt to a stub endpoint): the start (display load) takes 6.8 s and 166 MB; the first prompt sends its request after 114 s, takes 234 s CPU and peaks at 4,689 MB. The build before batch 5d took 163 s and 3.6 GB to start, and the process was gone when the prompt was sent (the host has 7.9 GB; an out-of-memory kill is the likely cause, not checked). On the 16 GB laptop a 158 MB session needs about 5 GB at the first prompt. B6-F4 (a window over the file for the model history) is the fix; until it lands the owner's largest sessions (158, 121, 104 MB) cost minutes and gigabytes at the first message.

## Transport errors behind ReadFailed (2026-12-15)

- The std HTTP client reports a failed socket as a bare `ReadFailed` or `WriteFailed` and keeps the cause on the connection (`connection.stream_reader.err`, `stream_writer.err`; `std/http/Client.zig` `receiveHead` says so). `http_client.retryLoopWithPolicy` passed the bare name on, and `pi_http_error.transportText` keeps a bare request `ReadFailed` fatal on purpose (decoders and TLS records raise it too). So a reset while the head was awaited (the owner switching to a VPN mid-turn) ended the run as `runtime:provider_start:ReadFailed` with no retry. Take the cause off the connection where the std call fails (`readCause`/`writeCause`); keep the bare name only when no socket error is behind it.
- A FIN and a RST are different tests. A peer that closes cleanly gives `HttpConnectionClosing`; only an abortive close (`SO_LINGER` 0, or the AFD abortive disconnect on Windows) reaches the socket-error path.

## Local dates in Blackhole (2026-12-16)

- Validate the calendar fields before converting them to unsigned integers for a fixed-width display. Zig 0.17 prints a sign on positive signed values.
- Check the digits in a known date. Length and punctuation alone also match the unknown date marker.
- Record the event time in milliseconds on a new Pi message. Keep the first timestamp across later chunks. Blackhole reads this field independently of the entry date.
- Exercise time readers on a saved document. Its parser preserves JSON number text, which an in-memory integer fixture misses.
- Keep an imported message timestamp separate from the entry date. Check missing, zero and nonzero values through an import and export.
- Test adjacent assistant entries, including interrupted replies. A native stream stop can precede usage, so only an imported entry boundary should close the projected message.
- Record whether a real entry date parsed to zero. Missing and malformed dates use the session date even when the message has its own timestamp.
- Synchronize keyboard tests on a joined turn or the current setting row. A streamed prefix and a fixed delay can both arrive before the action is available.
- Reject invalid fields and empty fractions before calculating a timestamp. Share calendar checks across saved entries, observer dates and HTTP retry dates.
- A deadline can win before the client connects. Wake the test listener before joining it, and exercise shutdown with no client and a bounded wait.
- Keep probe data alive until both the worker and its waiter have finished. A test timeout can return while the worker is still writing its result.

## Event-heavy sessions (2026-12-28)

- Measure repeated turns with small stream fragments, a compaction and a mid-reply save. A fixture with the same byte count in a few messages misses the cost of decoding a million events.
- Keep offsets into a validated file while selecting context. Check the selected bytes again on that handle and give returned events their own storage. Keep a metadata view read-only.
- Count complete document loads inside a hook. Reuse the turn document and index overrides once before walking a long parent chain.
- Test a failed save followed by a failed cleanup and a retry. A complete last row does not prove the caller accepted the save. Replaying an uncommitted batch can duplicate a queued event or resurrect a rejected one.
- Keep a real reader open during publication on Windows. A file lock protects its bytes, and the read-only snapshot must also share DELETE for an atomic rename to leave that reader on the old file.

## Session suffix edits (2026-12-29)

- Count bytes written and track file identity across several flushes of one assistant reply. A small change in file size can hide a full copy on every flush.
- Bound both suffixes and count the undo record when deciding whether a short edit saves writes. Preserve all the intervening native batches.
- Use the same cut for the forward write and rollback. Inject a short write, a sync failure and a failed rollback, then check that recovery restores the original and one retry publishes exactly once.
- Keep passive readers out of recovery. Hold an actual exclusive lock in tests and check a leftover journal separately. A refused snapshot is insufficient evidence to classify pending data as orphaned.

## Parallel tools and shared stores (2026-12-29)

A tool that saves something for itself runs on the tool's thread, beside the turn and beside the other tools of its batch. `fetch_content` appends a session record that way. The session writer and the store of fetched pages had no lock: two fetches that ended together emptied each other's queue, and the slice behind `prior_len` panicked with "start index 1 is larger than end index 0". Guard a store where its state lives, not in one of its callers, and test it with threads that do what the tools do.

Read the crashing build from the exe, not from the installed version. A session keeps the exe it was started with, so match the frames against the rollback copies first. The strings a function refers to name it in seconds. A symbol build takes a quarter of an hour.

Put what changes every second in the live strip. A chat row above the screen is history in the regular layout, and redrawing it repaints everything below. Change it when the state changes.

A result's details are read by other programs too. Pi's row for `subagent` takes the length of `details.results`, so a record without that list would have broken the session there.

Prove that a new test runs: read its name in the list the test binary prints. A narrow filter also drops the tests that import a file, and with them the tests inside it. So `web_access.zig` ran in the full suite and not under `-Dtest-filter="PZZ parallel"`, and a check with the fix taken out passed because the test was not there. Register such a file in `src/tests.zig`.

Run the tests with a real parent and child on Windows before an install. The change that lets a json run read its prompt from stdin asked "is stdin a terminal?" also in runs that had a prompt. The stdin of a child is its channel, a thread is reading it, and on Windows the question waits for that read: no agent started. The Linux suite was green, the Windows jobs of the workflow were skipped, and `P20-C actual parent and child` hangs there on the first try.

## What the model is told, and workflows (2026-12-30)

Read the whole request a run sends before you change what the model does. A capture of one "hi" was 127 KB: the prompt said Pi and pointed to Pi's documentation, two skills taught options that `subagent` refuses, and `subagent` itself said that it "has no workflows". A model that is asked for a workflow and reads that does not start one. Text that says what a tool is not teaches the model the word and closes the door.

Port a package's tool and its skills together. A skill is part of the interface: when the tool is pz's, the skill of the original describes another one.

Do not list part of a catalogue. The cheapest tools that fit were mouse clicks and key presses, and the model took them for all there was. List everything, or say how to search.

A tool that is only declared after a search needs the search. Turning a tool `deferred` has to switch on `tool_search` in the same change.

A call that the script does not wait for can still be waiting when the script ends. `log()` right before `return` was lost until the host read the calls that were left.

A limit that other parts of the session share is not an error of the one that meets it. Agents of a workflow wait for a free place.

Zig 0.17 has no `**` for arrays and strings.

Try a feature with the real profile and the real default model before it counts as done. The unit, screen and keyboard tests of the workflow tool were green while a real workflow stood still for ten minutes: the profile's model tier pointed at a route that refused every request with tools, the retries hid it, and the strip said "Thinking".

Show a wait as a wait, with its reason. Pass the server's words up through every layer, from the child to the row.

Test the odd value end to end. "Return a list nested 300 deep" found text that outlived the engine it came from. The review had read past it.

Check the layout of a shared file against the package that is installed, not against one file in the profile. The one saved workflow at hand had been written by hand.

## Goals (2026-12-30)

Let the model end a loop with a line of text when the loop is the only one that reads it. `/goal` needs no tool, so the tool list and the prompt cache stay as they are, and a run without a goal hears nothing of it.

Read such a line as models write it: at the end of a sentence, in bold, in backticks. Do not read a sentence about the line.

Give every loop that starts turns by itself a way to stop: Esc, a failure, turns that move nothing, and a number. Say on the screen why it stopped and what goes on.

Opening a session starts no work. What was active is shown, and waits.

## Notifications (2026-12-30)

Ask what a terminal does with a sequence before you send it. OSC 9 is a message in one terminal and a progress bar in the next, and most say nothing about a sequence they ignore. Keep a table from terminal to bytes, and test the bytes.

Decide from what pz does, not from the event that ends a turn. A queued message, a goal and a retry each start the next turn after that event. One look per pass of the loop, after everything that can start work, sees only the real ends.

A terminal reports a change of focus, not the focus it has. Somebody who never left the window counts as absent until a key proves the opposite, and a key proves it only in a terminal that would have reported leaving.

A test that reads a name off the screen or out of a sequence finds more than the feature under test: `--name` of a new session was not shown anywhere until the session was opened again.
