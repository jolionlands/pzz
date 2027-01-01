# Permission modes

A permission mode says what pz asks you about before it does it. There are three.

| Mode | Flag and setting value | What happens |
| --- | --- | --- |
| full | `full` (the default) | pz asks nothing of its own. A run that names no mode does exactly what it did before there were modes. |
| accept edits | `accept-edits` | pz's own `edit` and `write` run when the file is inside the working folder, except in [folders whose files act later](#files-that-act-later). Every other call that is not a known read is asked about first. |
| ask | `ask` | Every call that is not a known read is asked about first. |

```sh
pz --permission-mode accept-edits
```

```json
{ "permissionMode": "ask" }
```

Any other value stops pz with an error that names the three.

## Which value counts

The flag wins. Without it, the mode is the `permissionMode` of your own settings
file (`~/.pz/settings.json`), and `full` when that names none.

A project's `.pz/settings.json` can lower that mode and cannot raise it: a
repository you check out does not get to give itself more rights. A value above
yours is not used, and pz says so on stderr. A file you name with `--config` is
your choice, so what it says counts.

The mode is not part of a session. Resuming or forking one takes the mode of the
run that opens it.

## In the terminal

**The footer** starts with `mode: ask` or `mode: accept edits` while one of them
is in effect. `full` shows nothing, whether it is the default or you named it:
the screen is what it was before there were modes. Once you have used the key,
the footer names `full` too, so you see where you are. In a narrow terminal the
mode keeps its place and the counters give way.

**Alt+A** steps from `full` to `ask`, `accept edits` and back to `full`. It works
while a turn runs, and then counts from the next tool call. A command that is
running is not stopped, and a question that is open still waits for your answer:
it has the keyboard until then.

- Agents that are running keep the mode they started in, and pz says so. An agent
  that starts later gets the new mode.
- The key does not go above a limit, and says what sets it: the mode of the agent
  that started this pz, or a [policy](security.md) that locks the command line.
  There it stops at what the settings say.
- It changes this pz process, not your settings file.
- Going to another project from the command center reads the flag and the settings
  of that project, but never gives more than you last picked with the key. Press
  Alt+A to raise it again.

## What is never asked about

`read`, `grep`, `find`, `ls`, `tool_search`, `skill`, `ask`, the run's own todo
list, and the tools that only look at what the run already has: `bg_wait`,
`recall`, `get_search_content`, and the `list` action of `subagent`.

Everything else is asked about: shell commands, `apply_patch`, the web tools,
starting agents and workflows, MCP and hub tools, and any tool pz does not know. An MCP
server's own word that a tool only reads does not change that. An MCP tool nobody
has approved yet is asked about a second time, by the [MCP approval](mcp.md).

A `codemode` script is not asked about as a whole. Each tool it calls is.

## The working folder

The working folder is the directory pz works in, not the repository around it.
Started in `repo/sub`, pz asks before it writes `repo/other/x.txt`.

A file counts as inside by where it really is. pz follows every link on the way,
so a link that leads out of the folder is outside. So is a link whose target
does not exist. A new file is judged by the nearest folder above it that exists.

pz judges the file just before it opens it. A program that swaps a folder for a
link in that moment is not caught.

## Files that act later

`accept edits` still asks before it writes a file below `.git`, `.pz` or `.pi`,
or in the Pi profile pz runs with, anywhere in the working folder. Git runs the
hooks and the commands it finds in `.git`, and pz reads its settings, agents and
prompts from the others. An edit there would do later what the mode asks about
now, and nobody would be asked then.

Here too the place the file really has counts, so a link into `.git` does not help.
Upper and lower case make no difference, because many file systems make none.
Other files you run yourself, such as a `Makefile` or a CI workflow, are
not asked about. When you start pz inside one of these folders, its files are the
work and run like any other edit.

## The question

Approve or Deny. Approve is for that one call: the same command asks again.
Several calls at once are asked about one after the other. When you deny one, the
model reads that you did, and goes on.

In `--mode rpc` with a Pi profile the client gets the question as an
`extension_ui_request` (see [RPC mode](rpc-mode.md)). In `--mode acp` the client
gets it as a `session/request_permission`, can allow the same call for the whole
session, and can change the mode (see [ACP mode](acp-mode.md#permissions)).

Print mode, JSON mode, native RPC mode and agents have nobody to ask. The call is refused, and
the model reads the mode and the reason. No key changes the mode there, and no
RPC command does.

## Agents

An agent that pz starts works in the mode its parent has at that moment, and
nothing it reads or is sent raises it. It has nobody to ask, so under `ask` it can only read.

## With `--native`

`full` leaves the approvals of native pz as they are. Under `ask` and
`accept-edits` the mode decides in their place.
