# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### pz in your editor

- `pz --mode acp` makes pz an agent of the Agent Client Protocol (version 1), which editors such as Zed speak. You get the model's words and thoughts, each tool call with its result, and the context and cost of the session.
- Each session works in the folder the editor names, with that folder's settings, and several can work at once. Cancel stops the model and its tools, and so does closing the editor.
- pz asks the editor for permission: when the permission mode asks, for an MCP tool nobody has approved, and for a plugin tool that confirms first. You allow the call once, allow the same one for the session, or reject it. "The same one" is the same command, the same file, or the same tool with the same arguments.
- The editor shows the three permission modes and switches between them, also while a turn runs. Without a setting the mode is `full`, as everywhere else.
- No answer within ten minutes is a no (`rpcUiTimeoutMs`). Cancel and closing the editor end an open question with its turn.
- Not yet: opening an old session from the editor, and the MCP servers the editor names. See `docs/acp-mode.md`.

### Permission modes

- `--permission-mode` and the `permissionMode` setting say what pz asks you about before it does it: `ask` (every command and edit), `accept-edits` (edits inside the working folder run) or `full`. `full` is the default, and nothing changes for a run that names no mode.
- `accept-edits` still asks before an edit below `.git`, `.pz` or `.pi`, or in the Pi profile in use: git and pz run what they find there later, without a question.
- The footer names the mode, and Alt+A switches it, also while a turn runs. It counts from the next tool call.
- A project's settings can lower your mode and not raise it. Nor does going to another project raise a mode you lowered with the key.
- An agent works in the mode of the session that starts it. Where nobody can answer, in print mode, in JSON mode and in agents, the call is refused and the model reads why.
- In `--mode rpc` with a Pi profile the client gets the question.

### Models of agents

- An agent without a model of its own runs on the model of your session. It used to take the default of the settings, also after `/model`, and in a workflow the `medium` tier.
- Tag models in the profile's `model-tags.json`, such as `private`, `fast` or `strong`. `model` takes tags in the `subagent` tool, in workflows and in agent definitions. Your own model comes first when it has them, and when one refuses the request the next one takes over.
- `/private` and `--private` keep a session and its agents on models with the tag `private`. pz checks each request before it leaves, and sends nothing when no model fits.

### Agents in worktrees

- `worktree: true` in the `subagent` tool runs the agent in a new git worktree, on a new branch from your HEAD. Agents can change the same files at once, and yours stay as they are. Nothing is merged.
- The answer names the branch, its commits and the changed files, and says when you have uncommitted changes that the agent did not see.
- A worktree with work stays, also when the agent failed or was stopped. One without is removed. Outside a git repository the call is refused.

### Notifications

- pz tells you when it ends work that took 10 seconds or more, and when a question or an approval waits. The desktop notification shows the name of the session and `done` or `needs you`, nothing of the conversation. It works in Windows Terminal 1.26 or later, WezTerm, Ghostty, kitty, foot, urxvt and iTerm2, and in tmux with `allow-passthrough`.
- Nothing is said while the terminal is in front, if it reports that, or when you stopped the turn.
- `"notify": "bell"` in `settings.json` rings the terminal's bell instead, for any other terminal. `"off"` turns it off, `notifyAfterMs` sets the time.
- `notifyCommand` names a program of your own to start as well. Only your user settings can set it, not a project's.
- A new session started with `--name` shows its name at once. It did so only after it was opened again.

### Goals

- `/goal <text>` sets what you want in the end. pz works on it turn after turn by itself until the model shows that it is reached, or says what it needs from you.
- A row above the editor shows the goal, its turn and the time. `/goal pause`, `resume`, `edit` and `clear` control it, also while a turn runs. Esc pauses it at once.
- A failed turn, two turns without a tool call and 100 turns pause it, so it cannot run in circles unseen.
- The goal is saved with the session and survives closing pz. An opened session shows it paused.

### Workflows

- Ask for a workflow and pz runs one. The model writes a script that hands parts of the task to agents and combines their answers, and the new `workflow` tool runs it: phases, up to 16 agents at a time, answers checked against a schema, retries, and scripts saved by name. Scripts of the `pi-dynamic-workflows` package run too, except for what pz cannot do, which is refused with the way around it.
- The strip shows the workflow's phase and progress, the chat keeps one entry with its phases and agents, and Esc stops all of it.
- `/workflows` lists saved workflows and the ones of the session. `/workflows <name> [args]` runs a saved one.
- `bg_wait` waits for a workflow in the background, and `/subagents-stop workflow-1` stops it.

### Failed requests

- A request that the server says it cannot serve (`invalid_request_error`) is sent twice more within six seconds, then fails with the reason. A hub answers 503 that way when no provider of a model takes tools, and pz asked for the whole retry budget, eight times over two minutes.
- An agent whose last request failed passes on what the server said, with what it used. It could come back as done with an empty answer.
- `codemode` no longer ends with "Sandbox bridge broken" when a script returns a text that was cut in the middle of an emoji.
- The strip says when an agent waits to ask again, for how long and why. It said "Thinking".
- A long request on a slow uplink no longer ends in `HTTP idle timeout` while the server is still receiving it. The idle limit starts when the server has the whole request, and while it leaves the status line says `Sending` and how much is to go. An upload that stands still for the idle limit ends with the timeout, also when it used to hang.

### What the model is told

- The model is told that it works in pz. The prompt said Pi, and pointed to Pi's documentation of extensions and commands that pz does not run.
- The skills of `pi-subagents` and `pi-dynamic-workflows` are not offered to the model: they teach options that pz's tools refuse. You can still call one by name.
- `subagent` no longer says that there are no workflows. Its refusals point to `workflow`.
- An agent whose definition tells it to use `contact_supervisor` hears that there is no such tool.
- Skills are listed in one line each, and long descriptions are cut in the list.
- The hub's rarely used tools load through `tool_search`, which is switched on when they are there. The six that start an agent on the hub and follow it are declared as before.
- `codemode` lists the tools a script can call only when all of them fit. It used to list the shortest ones, such as mouse clicks, as if they were all.

### Agents and workflows on the screen

- Fixed a crash (`panic: start index 1 is larger than end index 0`) when two tools of one reply saved to the session at the same moment, such as two `fetch_content` calls. The session writer and the store of fetched pages take one save at a time now. The same race could also lose a page or save one twice.
- Fixed agents that never started on Windows in a run with a Pi profile. Since the change under "Prompts on stdin" a child asked whether its stdin is a terminal, and on Windows that question waits for the thread that reads it.
- The strip above the editor shows what each agent does now, its task, tools, tokens and time.
- The inspector (F6) lists each agent with its task and time, and shows what the selected one does now.
- `subagent` and `bg_wait` calls read as a list of agents with their task and outcome instead of arguments and receipts. They look the same after a resume.
- `/prompt-workflow` no longer freezes the screen while it runs. Its steps show in the strip and the chat, and Esc stops it.
- Hub workflow calls (`supervisor_*`, `subagent_*`) show their goal, progress and tasks instead of JSON.
- An agent reports its tools and tokens to its parent only when the parent asks, so sessions started before this version keep working with agents of this one.

### Prompts on stdin

- `pz --mode json -p < task.md` sends the whole file as one message. Before, every line was a turn of its own, and a line over 64 KiB ended the run. A Pi profile run reads a pipe that way without `-p` too, as Pi does.
- `pz -p < task.md` works in a Pi profile. It was refused with "print mode requires a prompt".
- `pz --mode json` without `-p` still takes one prompt per line in a native run and at a terminal. Blank lines are skipped now, and the line break is no longer part of the prompt.
- An empty pipe in a Pi profile writes the session header once, not twice.

### Voice controls

- Open `/voice` to select speech recognition and playback models, confirm downloads, preview a speaker or add a trusted registry. Compatible models can be added through JSON.
- Change the dictation key with `/voice key`, **K** in the voice picker or `/keys`. The default is **Alt+M**. Select **Off** to keep only the menu and command.
- Press Alt+M or enter `/voice record` to dictate an English draft. The meter shows input, time left and how to cancel. Use `/voice speak` for the last reply or `/voice say <text>` for a short passage.
- Cancelling dictation or starting without a speech pack keeps a queued Enter from submitting the draft.
- Build dictation and system playback with `zig build voice`. Use `zig build voice-full` to include a verified CPU runtime for Chotu voices. The standard build keeps working without audio dependencies.

### MCP approvals

- The TUI asks before it runs an MCP tool that is not approved yet: allow it once, allow it always in this project, or refuse. Such a tool was refused without a question before.
- "Allow always in this project" is kept in `~/.pz/mcp-trust.json` under the project's root directory. `pz mcp approve` still approves a tool for every project. A server the project's own files name asks every time.
- Runs without a terminal still refuse a tool that is not approved.

### P20 part C: the rest of the `pi-subagents` commands

- `/subagent-cost` collects from the session branch, the tool-result details, the workflow
  receipts, the async status files and the artifact metadata, as the package does.
- `/subagents-doctor` prints the package's nine sections; the spawn limit
  (`maxSubagentSpawnsPerSession`) and the async capacity (`maxActiveAsyncRunsPerSession`) are
  enforced by the run with the package's refusal texts.
- `/subagents-refresh-provider-models`, `/subagents-generate-profiles` and
  `/subagents-check-profile` build the provider catalog from the run's registry, probe each
  model with the run's own binary in print mode, and generate and check the profiles.
- `/subagents-watchdog` has every form of the package's command, the layered settings, the
  model recommendation and the main watchdog's review runtime, fed by the run's session events.
  [Record](docs/parity/2026-11-04-p20-subagents.md).

### Questions over RPC

- A Pi run in `--mode rpc` asks its client what a terminal would ask the person. It sends Pi's `extension_ui_request` (`select`, `confirm`, `input`, `editor` and `notify`) and reads the `extension_ui_response`, so the `ask` tool works there.
- A question ends with its answer, a cancel, `abort`, the end of stdin, or after `rpcUiTimeoutMs` (ten minutes). A late, unknown or unfitting response gets a failed response that says why.

### Current-instance session foundation

- Use canonical Pi v3 documents with complete branch/plugin metadata and image
  retention. Share durable history across resume, fork, compaction and export.
- Add local `/undo [n]` with editor restoration and retained abandoned branches;
  add explicit config-free native-v1 conversion to a separate destination.
- Make session selection and fork publication transactional; fix terminal picker
  Enter/Tab scope, Escape timeout handling and allocation-error cleanup.
- Record Windows candidate checks in
  [session validation](docs/parity/2026-10-20-session-undo-validation.md).
  The bounded full suite remains inconclusive; published binaries are unchanged.

### Comments from the file viewer

- In `/readfiles`, press `c` on a line, or on a selection made with `v`, to comment on it. Enter puts `path:line`, the quoted lines and the comment under the message you are writing. Nothing is sent until you send it. `C` comments on the whole file.
- The footer of the viewer offers only keys that work: `d`, `m` and `[` `]` are gone, `n`/`N` appear once a search has matches, and `v` leaves the selection. The browser offers `p` where there is room for the preview.

### Parity port (pi v0.85.1 -> pz)

The pi coding harness is being ported to pz in full. The authoritative spec is `PARITY.md`
(91 core rows plus ~97 rows found by the audits) and the plan is `ROADMAP.md` (a 20-agent,
5-wave programme). The authoritative tally is the one recomputed from the rows
themselves in `PARITY.md`; the wave-1 baseline was 38 PRESENT / 21 PARTIAL / 30 MISSING /
2 N/A.

#### Added
- **MCP client (pz-native; pi v0.85.1 has none).** A stdio client with `initialize`,
  `tools/list`, `tools/call`, timeouts and job-object teardown, wired into the tool registry
  and spawned from the runtime.
- **MCP over HTTP**, for the remote Hub endpoint: a POST with
  `Accept: application/json, text/event-stream`, a bearer token from `token_file` or
  `token_env`, `Mcp-Session-Id` replay, no redirects, and SSE framing. Live-verified
  against the real Hub endpoint.
- **MCP config discovery** across the six locations pi uses, with the live per-server
  dialect accepted (`env` as a name-to-value object, `disabled`, `platforms`, `hosts`,
  `tags`), and the top-level `_schema` key tolerated.
- **A per-tool MCP approval gate** that is default-deny, puts the tool name in the trust
  key, and always prompts for a project-scoped server. The spawn gate runs before the child
  process is created, so a model cannot reach a server the operator did not approve.
- **A native Gemini (Google) provider**, plus a custom Anthropic-compatible endpoint that
  is built rather than refused, and pi's `google-generative-ai` dialect.
- **pi's exact `apiKey` syntax**: a bare word is a literal, only `$VAR` and `${VAR}` are
  references, `$$` and `$!` are escapes, an unset variable is `error.KeyUnset`, and a
  `!command` key runs argv with no shell and a scrubbed environment.
- **`$VAR` / `${VAR}` interpolation** inside larger literals, and the `authHeader` option
  that sends `Authorization: Bearer`.
- **The context-file system.** `AGENTS.md` and `CLAUDE.md` are discovered per directory,
  `AGENTS.override.md` replaces the context of its own directory, and `SYSTEM.md` and
  `APPEND_SYSTEM.md` replace and append the system prompt. All of them are trust-gated.
- **`@file` arguments.** A positional `@path` is split out of the prompt and its content is
  inlined through the path guard with a size cap; an image `@file` is attached to the turn.
- **Piped stdin.** Print mode reads the piped stdin when no prompt is given, and a piped
  stdin switches the interactive mode to the print mode.
- **Many positional messages.** `pz "one" "two"` sends both, the way pi does.
- **The resource commands.** The prompt templates are discovered from the user and project
  prompt directories and from the settings, and each is a `/name` command with pi's `${1}`,
  `${1:-default}`, `${@:N}` and `${@:N:L}` argument syntax. The skills are `/skill:<name>`
  commands, and pi's `disable-model-invocation` and `user-invocable` frontmatter keys gate
  them.
- **The user theme directory.** `~/.pz/themes` and `.pz/themes` are discovered, a theme name
  that does not resolve is an error rather than a silent fallback to dark, and
  `--use-theme name[/name]` takes a light/dark pair.
- **The release script.** `tools/wf/pz-release.ps1` builds both Windows targets, stages them
  under separate prefixes, and publishes them with a `SHA256SUMS` file.
- **The session lifecycle.** pi's flag conflicts are refused (`--fork` against
  `--session`/`--continue`/`--resume`, `--session-id` against the same), a session id has to
  match pi's pattern, `-r` opens the picker in a TUI and fails closed in a headless run, the
  session tree folds and unfolds with the node label and the timestamps, and only `.jsonl`
  exports as JSONL.
- **The keybinding table.** pi's Windows/WSL remap (`alt+p`, `ctrl+q`, `alt+q`, `alt+v`,
  `ctrl+f`, `ctrl+up`/`ctrl+down`, `ctrl+z`), a native Win32 modifier-state reader that
  resolves `user32` at run time, and a hotkeys screen that only advertises the chords the
  host can actually fire.
- **The Windows agent RPC.** The child harness is spawned over an inheritable pipe handle,
  the child is assigned to a job object that kills it when the parent goes, and the parent
  reads the pipe through the event loop's reader bridge. A subagent could not be spawned
  on Windows at all before this.
- **The model-level settings in `models.json`.** The model-level `compat`, `api`,
  `baseUrl` and `headers` are applied to the request, and `modelOverrides` is applied to
  the provider's own models, instead of being parsed and dropped.
- **`pz auth check`.** The third auth action, with `--json`, `--credentials` and
  `--no-refresh`, and exit 0 ready / 1 not ready / 2 error. `--model` works for every auth
  action, and the credential only leaves the process with `--credentials`.
- **The Windows update target.** `pz update` knows the `x86_64-windows` and
  `aarch64-windows` assets, the release workflow builds and publishes them, and the
  supported-target list names them.
- **A JPEG is resized like Pi resizes it.** pz vendors `stb_image.h` and `stb_image_write.h`
  (`vendor/stb`, with `PROVENANCE.md`) and reads and writes JPEG with them. The `read`
  tool now walks Pi's `image-resize-core.js` for a JPEG: the file is decoded first and a
  corrupt one is refused in Pi's words, the EXIF orientation is applied before the size is
  measured, a picture inside every limit goes out as its own bytes, and one that has to
  shrink is scaled into the model's box and sent as the first of PNG, then JPEG at 80, 85,
  70, 55 and 40, that fits the byte limit, a quarter smaller at a time down to one pixel.
  A PNG that is over the byte limit gets the same JPEG candidates. 26 tests (`B6-JPEG …`).

#### Fixed
- **The values of an MCP server definition were passed on as they were
  written.** Pi 1.4.0 resolves the `env` values of a server definition when
  the server starts (`pi-coding-agent/dist/extensions/mcp/runtime.js:51-71`,
  the rule is `core/resolve-config-value.js:21-96`): `${PZ_TEST_SECRET}` is
  the variable's value, and a value that starts with `!` is a command whose
  output is the value. pz passed the text on, so a server that reads its own
  environment saw `${PZ_TEST_SECRET}` instead of the secret. pz resolves the
  values the same way now, at the same moment, and a value it cannot resolve
  (an unset variable, a command that fails) stops the server, as it stops
  Pi's. There is no `${NAME:-default}` form: Pi has none either.
- **An MCP server was started without the user's environment.** pz built the
  environment of a stdio MCP server from a 30-name allowlist, so every other
  variable of the parent was dropped. The owner's `bmcp-minimax` reads
  `MINIMAX_API_KEY` out of its own environment, and a Pi-profile run that
  loaded `mmx.ts` answered every call with `No MiniMax API key configured`.
  Pi 1.4.0 gives a stdio MCP server the whole process environment and the
  values its definition carries on top of it
  (`pi-mcp/dist/transports/stdio.js:75`, `extensions/mcp/runtime.js:51-69`),
  and pz does the same now: the route's servers, which stand in for
  extension code that Pi runs in-process, included.
- **A provider was called with the name pz uses to select a model.** pz names a
  model `provider/id` when it selects one: that is the spelling the picker shows
  and the session keeps. The name went to the provider as it was, so a model
  picked from a `models.json` provider was called `hub/deepseek-v4-flash` and
  the endpoint answered that it knew no such model. A provider is now called with
  the id alone, the way pi calls it, and the id is the one the registry holds, so
  a model id that carries a slash of its own keeps it.
- **Two test harnesses could crash or flake the whole suite.** The PTY harness killed
  a child that ignored the quit keys and then waited for it; in Zig 0.17 a kill takes
  the child's id with it, so the wait asserted and the whole run died with a panic.
  The harness now knows the child was killed and does not wait for it a second time.
  The Windows reaper test made the reaper's wait fail with a **closed** handle; a
  closed handle's value can be recycled by another live handle, so in the full suite
  — where handles are created and destroyed constantly — the wait succeeded, the
  reaper never failed, and the test timed out. The test now uses a handle the reaper
  is not allowed to wait on, which fails the wait every time.
- **The ARM64 Windows build did not compile.** The picture decoder took the COM entry
  points out of `GetProcAddress` and cast them straight to function pointers. On x86_64 a
  function pointer has alignment 1 and the cast is free; on `aarch64-windows` it has
  alignment 4, and the cast is a compile error, so the `aarch64-windows` release target
  had not built at all since the picture decoder was added. The casts now go through
  `@alignCast`, the way every other pointer in that file already does.
- **`pz update self` on Windows.** The self-update could not replace the running
  executable: the loader maps the image, a mapped image cannot be unlinked, and the
  rename was refused with `ACCESS_DENIED`. The replacement now moves the live
  executable aside with `MoveFileExW`, which asks only for the delete access that the
  loader shares, moves the new bytes into the freed name, and sweeps the images that
  earlier updates left behind on the next run.
- **The pasted picture never reached the model.** On Windows the paste read the clipboard
  image and drew it in the transcript, but the picture stayed in the terminal: the path was
  not in the message and the file was deleted before the turn ran. The picture is now kept
  in memory as well, handed to the turn with the request, and attached to the user message
  the way an `@file` image is attached, so the provider receives an image part. The inline
  picture in the terminal is drawn as Sixel, which Windows Terminal has spoken since
  1.22; Kitty, iTerm2 and WezTerm are unchanged.
- The 0.15.1-to-0.17 `Reader.takeDelimiterExclusive` migration, which does not consume the
  delimiter. It made every later read return an empty line forever, which hung the whole
  test suite at test 82, hung every real model call at the end of the SSE stream, and
  returned an empty frame after the first agent RPC frame. A second, independent infinite
  loop in the same reader - an unlabeled `break` that left the `switch` rather than the
  loop - was fixed at the same time.
- `Child.kill()` followed by `Child.wait()`, which panics on Zig 0.17 because `kill`
  already reaps. Two sites.
- A double free in the prompt-template loader, where the template body aliased the freed
  file buffer, and an off-by-one in `${1:-fallback}`.
- A leak in the audit MAC computation: the HMAC input was built in an `Allocating` writer
  and freed only on the error path, leaking 749 bytes on every successful verification.
- `pz auth print-api-key` ran a `!command` credential through the unscrubbed runner, so a
  credential helper inherited every secret in pz's own environment.
- The MCP loader aborted a whole directory because one subdirectory had no `mcp.json`.
- **The bash tool denied every command on Windows.** The handler built its launch plan with
  `sandbox.prepareBash`, which answers `error.Denied` on every target that is not macOS,
  because `sandbox-exec` is macOS-only. The tool now builds the plan itself: macOS keeps the
  sandbox, and Windows runs the command in the resolved Windows shell with the working
  directory still confined to the workspace.
- **The policy tool registry had a fixed capacity of sixteen.** It wrote into a `[16]` array,
  so pz crashed with an index out of bounds whenever the user's real MCP configuration was
  loaded: the Hub server alone publishes 121 tools. The registry is allocated now.
- **A project `settings.json` was refused for using pi's own `enabledModels` array.** Only the
  comma-separated `models` string was in the project schema, and unknown fields are refused,
  so pi's own settings file could not be used.
- **The OAuth callback server never worked on Windows.** `ws2.recv` and `ws2.send` reject the
  AFD handle that `std.Io.net` creates, so the bytes never left the process. The same change
  fixed an HTTP request that was never released on an error path, where
  `std.http.Client.deinit` asserted and took the process down.
- **The property test read undefined memory.** `std.meta.eql` walks a bounded slice's
  undefined tail and the fuzz test read a union tag out of it, which killed the suite at
  test 609.
- **Three parity rows were stale.** `OPT-09` (`--resume` opens the session picker and is
  refused headless with `SessionPickerNeedsTty`), `WIN-03` (a real socket probe failure now
  surfaces instead of being routed to the reader-thread bridge) and `PROV-08` (the model-level
  `compat` block is merged over the provider's and applied to the request, and
  `thinkingLevelMap` is honoured) were re-verified against the source and re-labelled. The
  core matrix is now **80 PRESENT / 9 PARTIAL / 0 MISSING / 2 N/A**.
- **The clipboard gave up too early, and a busy clipboard was a test failure.** The product
  waited one second for another application to release the clipboard, so a paste failed on a
  machine where an editor was copying at the same time; the wait is three seconds now. The
  test helpers that read the clipboard back waited a second and then failed, and one of them
  propagated a busy clipboard as an error instead of treating it as contention: they now wait
  six seconds, and a busy clipboard is retried like any other contention. The unfiltered
  suite went from five clipboard failures to none.
- **The filtered test runs were lying.** `-Dtest-filter` prunes whole files, so a test in a
  file that `src/tests.zig` does not import directly never runs, and the step still prints a
  green. The filter is a **prefix of the fully qualified test name**, so
  `-Dtest-filter=core.providers.openai_compat` runs that module and
  `-Dtest-filter=clipboard` runs nothing at all. Only the unfiltered `zig build test`, run
  from the repository root, exercises the whole tree.
- **Three `compat` flags were parsed and dropped.** A models.json `compat` block could say
  `supportsStore`, `supportsDeveloperRole` or `supportsStrictMode` and pz ignored all three.
  The chat-completions request now follows them: the `store` field is sent only when the
  endpoint accepts it, the system turn travels as a `developer` message when the endpoint
  supports that role (for a reasoning model, the way pi sends it), and the tool definitions
  carry the `strict` flag when the endpoint supports it. An unknown `compat` setting is
  still refused.

### Added
- Native OpenAI streaming provider (`/v1/responses`) with text, reasoning, tool-call, usage, and stop/error event mapping.

### Changed
- Runtime native-provider selection is now provider-aware (`anthropic` and `openai`) instead of Anthropic-only.
- OAuth token refresh is now provider-scoped in shared auth code (`refreshOAuthForProvider`), with Anthropic and OpenAI using the same typed flow.
- Missing-provider diagnostics are now provider-specific for native providers and explicit for unsupported native labels.
- Removed Pi-parity-specific snapshot/doc naming from runtime/TUI tests and docs in favor of pz-owned behavior coverage.

### Tests
- Added comprehensive OpenAI provider unit tests for SSE event parsing, tool-call assembly, usage/stop mapping, and request-body conversion.
- Added auth unit tests for provider-specific refresh request encoding and unsupported-provider rejection.
- Added runtime regression for unsupported native provider labels when `--provider-cmd` is not set.
- Added OpenAI parser property coverage for randomized tool-call argument assembly and stop-reason invariants.
- Added auth parser/request-encoding regressions for escaped callback payloads and form token exchange bodies.
- Added stream parser fuzz coverage for malformed frame inputs with typed-error invariants.
- CI now enforces deterministic mutation and test-impact gates (`tools/ci/mutation_gate.sh`, `tools/ci/test_impact_gate.sh`).

## [0.1.8] - 2026-02-23

### Changed
- Compaction status is now shown in the border status line as a transient `compaction` indicator with spinner/blink treatment; the ambiguous footer `(auto)` badge was removed.
- Manual `/compact` now drives the same compaction indicator path as auto-compaction.

### Fixed
- Markdown tables now render with full Pi-style enclosure (`┌┬┐`, `├┼┤`, `└┴┘`) and stable per-column padding so column boundaries stay aligned.
- Markdown table height accounting now includes border/separator rows, preventing scroll/tail math drift around table blocks.
- CI push failures caused by unformatted table-render changes were eliminated by formatting and validating the full CI command set (`fmt/build/check/test/perf`) before release.

### Tests
- Added transcript and e2e fixture regressions verifying table enclosure glyphs, column alignment, and explicit space padding around cell contents.
- Added harness/panels regressions for compaction indicator lifecycle and placement.

## [0.1.7] - 2026-02-23

### Changed
- Footer status line now prioritizes token/accounting data and shows input/output tokens as `R... W...` (matching Pi-style read/write labels).
- Footer no longer shows provider prefix or input-mode/queue counters (`(anthropic)`, `steering`, `qN`) to reduce clutter.

### Fixed
- Markdown table rendering in transcript view now preserves table row structure instead of wrapping pipe rows into broken layouts.
- Markdown scroll-state handling now advances table/header state correctly for skipped rows, preventing bold/header styling bleed during scrollback.
- Tool call/result transcript blocks now recolor post-factum on result (pending -> success/error) and keep grouped tool rows visually contiguous.
- Footer right-side model rendering now respects left-side stats width and no longer overwrites token/cost counters on narrow terminals.

### Tests
- Added transcript regressions for markdown-aware wrapping, table-row preservation, and skipped-row table-state correctness.
- Added footer regressions validating `R/W` token display and absence of mode/queue text.

## [0.1.6] - 2026-02-23

### Changed
- Updater/version HTTP client now initializes proxy settings from standard env vars (`http_proxy`, `https_proxy`, `all_proxy` and uppercase variants).

### Fixed
- Upgrade HTTP errors now extract meaningful HTML message text (`title`/`h1`/`h2`/`p`) instead of printing truncated markup.
- HTTP 400 upgrade failures now report a targeted hint for proxy/header rewriting scenarios.

### Tests
- Added updater regression covering HTML error-message extraction for 400 responses.

## [0.1.5] - 2026-02-23

### Fixed
- TUI now decodes SS3 arrow sequences (`ESC O A/B`) so Up/Down navigation works in command preview and overlays on terminals using application-cursor mode.
- Slash-command transcript writes now sanitize invalid UTF-8 instead of crashing, preventing `/upgrade` and other command outputs from aborting the UI on non-UTF-8 bytes.

### Tests
- Added input parser regressions for SS3 Up/Down arrow decoding.
- Added runtime regressions for lossy UTF-8 sanitization and safe transcript insertion of invalid command output.
## [0.1.4] - 2026-02-23

### Added
- Shared user-facing error reporter for CLI, TUI, and RPC command paths with actionable `reason` and `next` guidance.

### Changed
- `--upgrade`/`/upgrade` now return structured outcomes and detailed diagnostics (operation, transport/http cause, response snippet, and recovery guidance) instead of opaque error codes.
- Resume-session overlay flow is now centralized so both startup and interactive `/resume` paths use the same picker behavior.

### Fixed
- Command and RPC failures no longer surface raw internal error names by default in user-facing output.
- Improved tool-value validation hint to show accepted tool names directly in the message.

### Tests
- Added update diagnostics tests for HTTP-failure message formatting and response-sanitization behavior.
- Added session-restore UX tests covering resume overlay listing, ordering, and up/down arrow wrap navigation.
- Added explicit runtime test for `-r` (resume latest session) behavior.

## [0.1.3] - 2026-02-23

### Changed
- Native provider auth now accepts environment credentials, with `ANTHROPIC_OAUTH_TOKEN` taking precedence over `ANTHROPIC_API_KEY`.

### Fixed
- Resolved startup failure on machines configured only with `ANTHROPIC_API_KEY` where native provider init previously fell back to `provider_cmd` error.
- Improved missing-provider diagnostic text to direct users to Anthropic auth env vars, `/login anthropic <key>`, or `--provider-cmd`.
- Removed a non-deterministic runtime test skip guard allocation path that could leak under `zig build test`.

### Tests
- Added auth unit tests for env credential precedence and file auth parsing/missing-file behavior.
- Updated runtime no-provider test expectation for the new provider-unavailable diagnostic.

## [0.1.2] - 2026-02-23

### Added
- Self-upgrade support via `--upgrade`, `--self-upgrade`, `/upgrade`, and RPC `upgrade`.
- Release update notifications in TUI with direct upgrade guidance.
- Background-job spinner animation in the footer while jobs are running.
- Footer status now consistently shows project path and active branch.
- New built-in `ask` tool for structured interactive question flows in TUI.
- Input mode toggle (`Alt+Down`) for `steering` and `queue`, with footer status (`mode ... qN`).
- Queued-message picker (`Alt+Up`) to navigate queued prompts and restore one into the editor for editing.
- Persistent background job journal with startup recovery and stale-job cleanup.
- UX behavior spec covering command, footer, bg, and ask-tool behavior.

### Changed
- Release artifacts remain focused on 3 targets: `x86_64-linux`, `aarch64-linux`, `aarch64-macos`.
- Command preview list now includes `upgrade`.
- Top-level runtime execution now uses a labeled `switch` state machine (`init_provider -> init_store -> dispatch -> done`).
- Tool schema generation supports per-tool schema overrides (used by `ask` for nested question payloads).

### Fixed
- Version update notice no longer depends on a one-time startup poll; it appears when async check completes.
- Branch detection in JJ working-copy states now falls back correctly (including parent bookmark lookup).
- Long project paths no longer hide the branch in narrow footer layouts.

### Tests
- Added updater tests for archive extraction, missing binary edge case, and atomic install replacement.
- Added parser/CLI tests for upgrade flags and command dispatch.
- Added footer tests for branch visibility with long paths and JJ bookmark parsing behavior.
- Added input queue tests for `Alt+Down` mode switching, queue overlay selection/edit restore, and queue footer state.
- Added `ask` tool tests for hook wiring, empty-question validation, and hook-failure surfaces.
- Added bg journal tests for replay, cleanup, malformed lines, and stale-entry recovery.
- Added snapshot coverage for slash command + bg lifecycle flow.
- CI now enforces parser performance budget with an explicit ReleaseFast perf gate.

## [0.1.1] - 2026-02-23

### Changed
- Removed `x86_64-macos` from release builds and artifacts.
