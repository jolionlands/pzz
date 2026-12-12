# Sessions

pz saves every session as a JSONL file. The file is the record of the
session, and it is what `/resume`, `/fork` and `/tree` work on.

## Where the sessions live

| Where | The path |
|---|---|
| The default | `.pz/sessions` under the working directory |
| The user setting | `sessionDir` in `~/.pz/settings.json` |
| One run | `--session-dir <PATH>` |

The session id is the file name without the `.jsonl` extension.

## Starting a session

```powershell
pz                             # a new session
pz --name "my task"            # a new session, named
pz --session-id <ID>           # the session with that id, created if it is missing
```

`--session-id` uses the exact id. A new file is published after its first
assistant message. It is the way to pin a session id from a script.

From an open PZ session, submit `/new` to start fresh in the same directory.
PZ keeps the current tools connected and saves both sessions so you can return
to either one, even before sending a message. With `--no-session`, they stay private.
To choose a folder, press Left at an empty prompt and then `n`. The first row,
**Start session here**, opens a fresh session in the displayed folder. Use Up
or Down and Enter to browse a subfolder or `..` for its parent. Press `p`
to type or paste a folder path, then Enter to browse it. Esc from the folder
list returns to the command center. Starting the session reuses the current terminal. Open a
separate PowerShell tab and run `pz` to keep both terminals active.

Press Left at an empty prompt to browse sessions. Ctrl+G switches project
scope. Use Up or Down to select a session and Enter to open it. Press Esc from
the list to return to your prompt. See the [command-center keys](keybindings.md).

## Continuing and resuming

```powershell
pz -c            # continue the most recent session
pz -r            # open the session picker
pz --session <ID|PATH>
```

`--session` takes a session id, a prefix of one, or a path to a `.jsonl`
file. A prefix must match exactly one session: when it matches more than one,
pz refuses with an ambiguity error rather than picking one.

The most recent session is the one with the newest modification time in the
session directory.

## Forking

```powershell
pz --fork <PATH|ID>
```

A fork copies the complete session document into a new one and records the
source filename in its header. The source and its abandoned branches survive.

`--fork` may not be combined with `--session`, `--continue`, `--resume` or
`--no-session`. `--session-id` may not be combined with the first three
either. The check runs after the whole command line is parsed, so the order
of the flags does not matter.

## Turning the persistence off

```powershell
pz --no-session
```

The session is not written and no session is loaded. The run still works.

## Inside pz

| Command | What it does |
|---|---|
| `/session` | The current session: the file, the id, the name, the message counts. |
| `/sessions` | The list of the stored sessions. |
| `/tree` | Select a branch entry in the current session. |
| `/fork [id]` | Choose a user turn to fork, or fork the session you name. |
| `/undo [n]` | Rewind user turns and restore the selected prompt to the editor. |
| `/new` | Start a new session. |
| `/resume [id]` | Resume a session. |
| `/name <name>` | Set the display name. |
| `/export [path]` | Write the session out. |
| `/share` | Share the session. |
| `/clear` | Clear the transcript. The session file is not touched. |

`/clear` empties what is on the screen; the file on the disk still holds the
whole session.

`/undo [n]` restores the nth prior user prompt for editing and retains its old
answer as a branch. A count beyond available history reports the actual count.
It refuses while busy. Cancellation before publication leaves the cursor and
editor unchanged; it does not reverse file edits. Cancellation is checked around
document preparation and during traversal, not inside whole-file parsing.

`/tree` shows the current document's retained branches. Enter selects a row;
Escape closes the picker. Selecting a user prompt opens it for editing at its
parent. This picker does not expose the former global tree's folding controls.

## The session lists

`/resume`, `/sessions` and `--resume` open at once, whatever the size of the
folder. The folder's file names are listed first, then the files are read in
slices between key presses: the header line shows `Loading N/M` while files
are left, and the list fills in. Each row needs a few facts (the title, the
name, the message count, the age, the text the search reads), and they come
from a bounded read of the file, never from the whole session. The rows live
in memory that goes back when the picker closes.

- A session whose file cannot be read keeps its row, titled
  `(unreadable) <id>`, and one line says how many could not be read and why.
  A folder that cannot be listed says so; a folder that does not exist yet is
  an empty store.
- The picker's search reads the first 16 KiB of each session's message text
  (pi reads all of it). A word deeper than that into a very long session is
  not found by the search; the session is still listed.
- The command center reads the head and the tail of each file on a background
  thread, so it never waits for a session either. A session file the store
  refuses (access denied) is counted, shown by its id marked `(unreadable)` in
  the folder on screen, and one line says how many session files and project
  folders could not be read; a scan that reads everything says nothing.
- A last line with no newline after it is torn: the pickers never count it,
  and the session document refuses the file the same way.

## Resuming a large session

Resuming draws the transcript from the session file. A tool result longer
than 64 KiB is drawn from its first 8 KiB of text and a line that says how many
bytes of it stay in the file; the file itself is never changed, and the model
reads the whole conversation from the file when the next turn starts. A
session with no such result is read whole, as before. The file is indexed
first (`core.session.index`: the offset, length and kind of every line, 24
bytes a line however long the line is), so what a resume holds does not grow
with the size of its tool results. pz's own event records (`pz.events`), which
repeat the tool outputs, are cut the same way.

On the first prompt after a resume, pz reads and validates the entire session
graph, including inactive branches. It sends the selected branch with any
applicable compaction. Replay readers discard the file buffer before building
the model history. A display excerpt is read-only and cannot be saved over
the session. Editable documents keep original bytes for noncanonical rows.
The save checks the file revision under lock in 8 KiB chunks.

### Large-session measurements

On Linux with Zig 0.17.0 in ReleaseSafe mode, a synthetic 32 MiB session
produced the following medians over three runs per configuration. The timer
started when the process launched. The first request was measured when the
local HTTP server received the request headers. Peak memory samples came
from the process high-water mark every 10 ms.

| History | Revision | First request | Total | Peak RSS |
| --- | --- | ---: | ---: | ---: |
| Compacted | 0d97769 | 9.019 s | 16.096 s | 208.2 MiB |
| Compacted | c9a0350 | 1.318 s | 2.459 s | 110.5 MiB |
| Full | 0d97769 | 10.424 s | 17.796 s | 355.0 MiB |
| Full | c9a0350 | 1.715 s | 2.964 s | 257.9 MiB |

Each Pi v3 file contained 128 user messages of about 256 KiB, a side branch
and a retained prompt. The compacted variant added a summary. The print-mode
run used a local streaming provider and a fresh profile with automatic
compaction and retries disabled. The compacted request was 919 bytes and
included the summary. The full request was 33,560,953 bytes and included
the early prompts. Neither request included the side branch. Both included
the retained and final prompts.

Memory use still grows with the complete decoded graph and the size of the
outgoing request. These numbers cover this fixture and machine. Large tool
outputs, different platforms and remote provider latency can change the
result. A file-backed replay window remains open work.

## The session id

A session id may hold the letters, the digits, `.`, `_` and `-`. It must
start and end with a letter or a digit. Anything else is refused, so a
session id can never turn into a path.

## The files

| File | What it holds |
|---|---|
| `<id>.jsonl` | The complete Pi v3 document, branches and checkpoints. |
| `<id>.jsonl.lock` | Temporary publication lock held by a pz writer. |

See [Session format](session-format.md) for the format of the `.jsonl` file.

## The name

The display name is stored in the session file, in the events that carry it.
`--name` sets it at startup and `/name` sets it later.
