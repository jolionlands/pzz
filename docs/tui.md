# The TUI

pz's interactive mode is a full-screen terminal interface. This page is a tour
of it. The commands are listed in [Usage](usage.md) and the keys in
[Keybindings](keybindings.md).

## The layout

```text
┌──────────────────────────────────────────────────────────────┐
│ the transcript: your messages, the answers, the tool calls   │
│                                                              │
├──────────────────────────────────────────────────────────────┤
│ the tool panel: what is running right now                    │
├──────────────────────────────────────────────────────────────┤
│ cwd (branch)                                   shift+drag    │
│ tokens  cost  ctx  bg  turns                    model  provider │
└──────────────────────────────────────────────────────────────┘
```

The **transcript** is the scrollback: the messages, the answers, the thinking
blocks and the tool calls.

The **tool panel** shows the tools that are running, with their output
collapsed. Ctrl+O expands it.

The **footer** has two lines. The first carries the working directory and the
git branch, if there is one. The second carries the token counts, the cost,
the context gauge, the background job counters, the turn count, and the model
and the provider on the right. It starts with the
[permission mode](permission-modes.md#in-the-terminal) when pz asks about
something, or when you have switched the mode with Alt+A.

## The startup screen

A fresh interactive start opens with the **crest**: the `pz` monogram in half
blocks with a soft drop shadow, centred, over a framed welcome panel that names
the version and the tagline, the model and its thinking level, and the working
directory and the session. The panel follows the model: switch it (Ctrl+P,
`/model`) or change the thinking level (Shift+Tab) while the crest is on screen
and the panel names the new one. It is the first thing in the transcript,
above everything else. Its intro runs 1.8 seconds: particles converge on the
letters, which crystallize left to right in an aurora gradient that flows and
settles; a soft glow blooms around them; the monogram flashes as it locks in
and its shadow fades in; a wave runs once under it; the panel's frame draws
itself around the text as the version line types in; a light sweeps across
the letters, and sparkles twinkle around them. Then it stays still and costs
nothing. Any key skips to the settled crest, and the key still does what it
does. The text takes your theme's accent, muted, dim and text colours, and on
a light theme the highlights, the glow and the shadow take deeper tones, so the
intro reads on a light terminal too.

The crest has three sizes. A terminal at least 72 columns wide and 34 rows tall
gets the large one (six rows of art, the wave's row and a five-row panel), one
at least 44 columns by 24 rows the medium one (four rows of art over a two-row
panel whose borders carry the text), and anything smaller one line and the run
line, so the crest, the summary and the editor fit the first screen together.
When the terminal is resized, the crest is drawn again, centred in the new
width, at the size the new terminal gets.

In the regular layout (`tuiMode: "regular"`), rows that scroll off the screen
stay in your terminal's scrollback, and pz does not redraw them. A start
taller than the screen (`--verbose` on a short terminal) shows the settled
crest without the intro, and any output that would push the crest off the
screen during the intro (a notice, an MCP status row, a paste) snaps it to its
settled frame first.

There is no crest when the session is resumed (the conversation is shown
instead), with the quiet startup, when pz starts with an opening message (any
start that passes a message on the command line: `pz "fix the build"` in the
TUI as much as `-p` print mode), without a terminal, with `PZ_NO_ANIM` or
`NO_COLOR` set, or on a terminal without colour. A terminal with only 16
colours gets the settled crest without the intro.

Under the crest come the hints and a few summary lines that fit the width:

```text
escape interrupt · ctrl+c/ctrl+d clear/exit · / commands · ! bash · ctrl+o more
Type /startup to show full startup help and loaded resources.
pz can explain its own features. Ask it how to use or extend pz.

context     ~/AGENTS.md, ~/CLAUDE.md, ~/Development/AGENTS.md (+1)
skills      15 · accessibility, b70-hardware, b70-model-port (+12)
extensions  5 native · 12 without a pz port
what's new  3 changes since your last run · /changelog
```

A native run says `@path to attach a file · /startup for full startup help and
loaded resources` under the hints instead. The warnings pz printed while it
loaded the run (Pi files that drifted from what pz was reviewed against, an
installed Pi version pz was not reviewed against, a bmcp binary the route did
not find, MCP tools no tool can reach) are one line under the summary: the
first warning, how many more there are, and `/startup`. The warnings that took
tools away (the bmcp and MCP ones) come first, so the line names the problem
that changed what the run can do. A TUI run whose
input is not a terminal has no `/startup`, so it prints every warning whole on
stderr instead.

**`/startup`** (typed in the editor, or as the run's first message,
`pz /startup`) prints everything the summary condenses, at any time: the
version and the run line, every key, every context file, every skill with its
description, every extension pz runs, one warning line per extension that has
no pz port, and every warning of the start. **`--verbose`** prints the startup
screen in that long form instead of the summary. The `quietStartup` setting
works as before: `true` prints no crest, header or summary, and `"header"`
prints the crest and the hints without the summary. The warnings line is shown
either way: a warning is a problem to see, not startup decoration.

## The editor

The editor sits above the footer. See [Keybindings](keybindings.md) for editing
and history shortcuts.

Enter submits a message. While the agent is working, Enter queues a steering
message and Ctrl+Q queues a follow-up. POSIX terminals also support Alt+Enter
for follow-ups. The queue appears above the editor. Use Alt+Q or Alt+Up to
restore queued text for editing before switching sessions. The hint shows
Alt+Q on Windows and WSL and Alt+Up on other systems.

If the session cannot be saved, pz keeps the visible answer and shows
the first write error for the turn. When the error ends the turn, pz
keeps queued text for editing until you restore it. A later background
turn cannot send the drafts. Check the session location before retrying.
The latest answer may be missing from saved history.

In a Pi profile, steering can change the current turn. After all tools in a
batch finish, pz saves steering messages and includes them after the tool
results in the next model request. Follow-ups wait until the turn ends.
If there are no more tools, remaining steering goes before follow-ups.

Use `/settings steering` and `/settings follow` to send one or all waiting
messages of each kind at a time. Each message keeps its own user entry.
Older messages go first. New arrivals wait for the next batch. Restore
only takes messages still waiting. A steering message already being saved
returns to the queue if that save fails.

## The overlays

Several commands open an overlay panel over the transcript:

| Overlay | Opened by |
|---|---|
| The model picker | Ctrl+L, `/model` |
| The session picker | `/sessions`, `/resume` |
| The fork picker | `/fork` |
| The settings screen | `/settings` |
| The login screen | `/login` |
| The logout screen | `/logout` |
| The queued-message list | the queued-message indicator |

## The pickers

The model picker and the session picker are fuzzy-search lists. Type to
filter, Enter to choose, Esc to cancel.

The model picker lists the models of the cycle list plus the models of the
`models.json` registry.

## The session commands

| Command | What it does |
|---|---|
| `/session` | Show session totals, activity, ID and storage location. |
| `/session chart` | Show the token breakdown, including cached input. |
| `/status` | Show the provider, model, context estimate and session totals. |
| `/context` | Show just the provider, model and estimated context remaining. |
| `/rename <name>` | Rename the current saved session. |
| `/sessions` | The list of the stored sessions. |
| `/tree` | The session tree: the forks and the resumes, as a tree. |
| `/fork` | Branch the current session, or a chosen one, into a new session. |
| `/clone` | Continue the active branch in a new session. |
| `/import <path.jsonl>` | Confirm and open a local session copy. |
| `/trust` | Show how to choose project trust at startup. |
| `/llama` | Show how to configure a llama.cpp server. |
| `/new` | Start a new session. |
| `/resume` | Resume a session. |
| `/name <name>` | Name the session. |
| `/compact [instructions]` | Summarize earlier messages in the active session. |
| `/export [path]` | Write the session out. HTML by default; a path ending in `.jsonl` writes the log. |
| `/share` | Share the session. |
| `/clear` | Clear the transcript. The session file is not touched. |

Type these four commands directly into the idle composer. They cannot
be queued with Ctrl+Q or Alt+Enter or invoked through a prompt template.
`/trust` explains `--approve` and `--no-approve`. It leaves the trust
decision unchanged. `/llama` gives setup guidance only.

Use `/import "other history.jsonl"` for a filename with spaces. Choose
**Import**, then **Submit**. Cancel is selected by default and Esc cancels.
The file must be a regular local session log of at most 8 MiB. Import
opens a new session for the current working directory and keeps the current
provider, model and thinking level. **Your next prompt can send the imported
history to that provider.** Check the source before confirming.

Both clone and import leave the source file unchanged. In `--no-session`
mode they replace the conversation in memory without saving a session file.
On cancellation or failure, your existing conversation stays active.

Session totals cover all recorded messages and requests. In a
`--no-session` run the report and chart read the conversation in memory.
These commands do not create a session file.

The context estimate follows the current branch. It uses the most recent
applicable assistant usage and estimates messages added since then. After
compaction it waits for fresh usage. An unknown model limit is shown as
unavailable. The number of tokens left is an estimate before allowing for
the next response.

Type `/sta`, `/ren` or `/con` to find the local shortcuts. Profiles with
prompts or skills of the same name keep their own commands.

## Interrupting a command

During `/compact`, the status line shows progress and the remaining request or
idle time when a limit is active. Press Esc or Ctrl+C to stop the request.
Cancellation or a timeout before saving leaves the session unchanged. Once
**Saving compaction** appears, let the write finish.

Esc or Ctrl+C also stops a foreground `!` or `!!` command. Text typed while
the command runs stays available for editing. Pasted control characters are
part of the paste. If the 8 MiB input buffer fills, pz stops the command so
you can review the pending input.

## Goals

A goal is what you want in the end. pz works on it turn after turn, without
a new message from you, until it is reached:

```text
/goal Make every test of the parser green and explain each fix in FIXES.md
```

A row above the editor shows the goal, its turn and the time it took:

```text
 ▸ Goal  Make every test of the parser green and explain…     turn 4 · 12m
```

| Command | Action |
| --- | --- |
| `/goal <text>` | Set the goal and start. It takes the place of an earlier one |
| `/goal` | Show the goal, its state and what comes next |
| `/goal pause` or `/goal stop` | Stop after this turn. Esc stops at once |
| `/goal resume` | Go on |
| `/goal edit` | Put the goal into the editor |
| `/goal clear` | Drop it |

`pz "/goal <text>"` starts pz with a goal. A goal has up to 8 KB. Put more
into a file and name it: files and pictures of a message do not go into a goal.
Goals work on the screen only, not with `-p` or over RPC.

You can write messages in between. They are answered first, and then the work
on the goal goes on.

The model ends the goal itself. It has to check every part with its tools and
then write a last line, `GOAL REACHED:` with the proof. When only you can help,
it writes `GOAL BLOCKED:` with what it needs. Answer in the chat, and the goal
goes on.

A turn that ends to wait for agents in the background is not asked to go on
before they are done. The row says so, and `/goal resume` goes on without them.

pz pauses a goal when a turn fails, when two turns in a row use no tool, and
after 100 turns. `/goal resume` goes on from there. In Plan mode a goal waits
until you leave the mode.

The goal is part of the session. Open the session again and the goal is there,
paused: opening a session starts no work. `/tree`, `/fork` and `/undo` take the
goal of the point you go to, and `/new` starts without one.

## Watching subagents

With subagents enabled, start a worker by name. For example, if your
profile defines a worker called `scout`, this gives it one minute.

```text
/run scout[timeoutMs=60000] Find the relevant tests --bg
```

The status area above the editor shows up to five workers:

```text
 ⠹ 2 agents running · 1 done                          F6 details  Esc stop
 ├ scout #1  Survey the 2026 KV cache papers   12 tools · 45.2k · 1m10s
 │   Fetching arxiv.org/html/2612.15818
 ├ scout #2  Compare the transform codings      8 tools · 31.0k · 1m08s
 │   Writing the answer
 └ ✓ reviewer #3  Check the branch                  Done · 88.4k · 4m02s
```

A row has the worker's name and number, the first line of its task, the
tools it started, the tokens of its latest request and the elapsed time.
The line below says what it does now. That line goes first when the
terminal is short or narrower than 48 columns. In the last minute the time
that is left takes the place of the counters. When not every count fits in
the headline, timeouts and failures come first, and `+2` stands for two more
workers. The default and maximum run time are both 30 minutes.

In the chat a worker is one entry with its task. It changes once, when the
worker ends: how it ended, what it took and, for a foreground worker, how
its answer starts. **Ctrl+O** shows the whole task and answer. A wait for
several workers lists each one the same way.
Workers that are done, stopped, failed or timed out stay in the strip for
ten seconds. The inspector keeps the 20 most recent completed background
jobs from the current session.

Open the inspector with **F6** or `/subagents-fleet`. When another binding
uses F6, the strip shows the available shortcut, F7 or F8. Narrow terminals
open on the worker list. Press Enter to read the selected worker's details.

| Key | Action |
| --- | --- |
| j / k or Down / Up | Select the next or previous worker |
| J / K or Page Down / Page Up | Scroll the selected worker's output |
| Enter | Switch between the roster and detail view |
| p | Show the original task or return to the list |
| s | Write a message to a running background worker |
| D | Request a stop and confirm the target with Enter or Y |
| Esc | Cancel the current action or close the inspector |

For the selected worker the inspector shows its task, what it does now, where
it runs, the time and the counters, and its answer as it is written. Only the
selected worker's output is loaded for display. The preview shows at most the last 200 lines within a 24 KiB window. A finishing
worker has stopped taking messages. Stop and steer controls depend on the
current policy.

`/prompt-workflow <name>` works through its steps the same way. The strip
numbers them, as in `2/3 review`, and the chat gets a line for each step
that is done. The editor stays available, and Esc stops the step and with it
the workflow.

## Models of agents

An agent runs on the model of your session, also after `/model`. It takes
another one when you, the model or the agent's definition names it.

Nobody has to know the ids. Tag models in the profile's `model-tags.json`, the
best one first:

```json
{
  "tags": {
    "private": ["hub/box/qwen", "hub/shed/deep"],
    "fast": ["hub/flash", "hub/box/qwen"],
    "strong": ["hub/big"]
  }
}
```

Write a model as `provider/id`, with the two names that `pz --list-models`
shows. The tag names are yours; only `private` means something to pz.

A tag works wherever a model does: in plain words ("use fast agents for this"),
as `model: fast` in an agent's definition, and as `model` of the `subagent` tool
and of `agent()` in a workflow. `private strong` asks for both tags.

Your session's own model comes first when it has the tags, then the others in
the order of the file. When a model refuses the request, the agent starts again
on the next one, with what you told it in between. It never takes a model
without the tags. A model that is offline is not skipped: the agent fails and
says so. The watchdog's launch rules judge the models behind a tag, and leave
out those they block.

### Private sessions

```text
/private
```

keeps the session on models with the tag `private`, and the footer says so. pz
checks it before each request, for your own turns, for summaries and for agents.
A model without the tag gets nothing: the turn or the agent fails and says why.

- `/private off` ends it, and so does closing pz. Nothing else does: not
  `/undo`, `/tree` or `/new`, and not a session in another project.
- `pz --private` starts that way. A private session is private again when you
  open it later.
- Agents that were already working keep their model. pz says how many there are.
- Web, MCP and shell tools can still reach other services, and the tools of a
  hub can start agents there on any model. Take those away with
  `--exclude-tools` when that matters.
- What an earlier turn sent stays sent.

Tag only models that really run where you want your text to be. An id that a hub
can send to any host is not private, however it is called. When the file is
missing or broken, no model is private, and a private session sends nothing.

## Workflows

A workflow is a script that gives parts of a task to several agents and
combines their answers. Ask for one in plain words:

```text
Make a workflow that reviews my changes for bugs, speed and tests, checks
every finding, and save it as review.
```

The model writes the script and runs it with the `workflow` tool. While it
runs, the strip shows its name, its phase and how many agents are done, with
the agents below by the name the script gives them:

```text
 ⠹ review · Check, 2 of 2 · 3 of 5 agents done        F6 details  Esc stop
 ├ bug 1    6 tools · 18.2k · 21s
 └ bug 2    4 tools · 15.9k · 20s
```

The chat keeps one entry with the phases, each agent's outcome and the start
of the result. **Ctrl+O** shows the script and the whole result.

`/workflows` lists the saved workflows and the ones of this session.
`/workflows review` runs a saved one, and words after the name reach the
script as `args`. Esc stops the workflow and its agents. A workflow in the
background stops with `/subagents-stop workflow-1`.

A script is JavaScript in a sandbox without files, network or imports. It
has `agent`, `parallel`, `pipeline`, `phase`, `log`, `args`, `cwd`,
`workflow` and the helpers `verify`, `judgePanel`, `retry`, `gate`,
`loopUntilDry` and `completenessCheck`. pz shares these files with the
`pi-dynamic-workflows` package. They are in `~/.pi/workflows`, or in the
`workflows` folder of a profile of its own:

| File | What it sets |
| --- | --- |
| `saved/<name>.json` | A saved workflow. A save over one keeps the old one as `<name>.json.bak` |
| `projects/<project>/saved/<name>.json` | The same for one project. It comes first |
| `model-tiers.json` | The model behind `tier`. An agent that names no tier does not use it |
| `settings.json` | `defaultAgentRetries`, `defaultConcurrency`, `defaultAgentTimeoutMs`, `defaultTokenBudget`, `excludeSubagentTools` |

A project's own `model-tiers.json` and `settings.json` are not read, and
neither is `.pi/workflows` inside a project: a cloned repository could
put its own script under a name you know.

An agent works in the project folder and knows only its prompt. The options
`isolation`, `thread` and `cwd`, and `checkpoint()`, are refused with a
message that says what to do in their place. A model that refuses an agent's
request is not asked again. The result says which model and which tier it was.

## Workflows on the hub

A call that starts or reads a workflow on the hub shows its goal, a progress
bar and its tasks instead of JSON. Ctrl+O adds the full result.

Without `--bg`, a foreground worker leaves the editor available for drafting.
Close the inspector before pressing Esc to stop the foreground run. Use
`/subagents-detach` to let the job finish in the background.

A model that started background work can request the answer with
`bg_wait({id: "subagent-1"})`. A shorter `timeoutMs` on the wait leaves
active workers running. With `all: true`, completed results share a 64 KiB
answer budget. A clipped result includes the call to fetch that answer by ID.

## Background jobs

`/bg` runs a command in the background:

```text
/bg run <cmd>
/bg list
/bg show <id>
/bg stop <id>
```

The counters in the footer show how many jobs were launched, how many are
running and how many are done.

## The ask tool

When the model needs something only you have, it uses the `ask` tool. pz opens
a prompt in the transcript, waits for your answer, and feeds it back. The
answer is not a message: it does not go into the model context as a turn of
its own, and it does not enter the session log.

## The status line

The model, the provider and the thinking level are shown in the footer and
change as you move through them.

- `/model` and Ctrl+L pick a model. If several providers offer the same
  ID, typing that ID in full prefers the active provider within the picker
  scope, including after `/reload`. Use the arrow keys to pick another row.
- `/provider` changes the provider and keeps the current model ID. It
  removes an old provider prefix and preserves literal slashes in the ID.
  If the ID would be reinterpreted as another model reference, the command
  leaves the selection unchanged. Pick a model on the desired provider.
- `/thinking` and Shift+Tab change the thinking level.

## Reloading

`/reload` reloads the context files, the skills, the prompt templates and the
themes from disk, without restarting pz.

## Leaving

Ctrl+D quits when the editor is empty. Ctrl+C clears the editor, and quits
when the editor is already empty. `/quit` and `/exit` leave as well.

The terminal is restored to its original state on the way out, whether pz
exited normally or not.
