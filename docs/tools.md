# The tools

pz gives the model eleven built-in tools. This page lists them, their
parameters and their limits.

## Enabling and disabling tools

```powershell
pz --tools read,grep,find,ls
pz --exclude-tools bash,write,edit
pz --no-tools
pz --no-builtin-tools
```

`--tools` enables only the named ones. `--exclude-tools` disables the named
ones and leaves the rest. `--no-tools` disables all of them.
`--no-builtin-tools` disables the built-ins and leaves the tools that are not
built in, the MCP tools, alone.

Inside the TUI, `/tools` shows the enabled set and changes it.

The names are `read`, `write`, `bash`, `edit`, `grep`, `find`, `ls`, `agent`,
`ask`, `skill` and `web`.

## The table

| Tool | What it does | Timeout |
|---|---|---|
| `read` | Read a file | 2 s |
| `write` | Write a file | 2 s |
| `edit` | Replace a substring in a file | 2 s |
| `bash` | Run a shell command | 30 s |
| `grep` | Search the file contents | 10 s |
| `find` | Find paths by name | 10 s |
| `ls` | List a directory | 2 s |
| `agent` | Run a child agent | 120 s |
| `ask` | Ask the user a question | 120 s |
| `skill` | Load a skill into the context | 2 s |
| `web` | Fetch an https URL | 30 s |

## The parameters

### `read`

| Parameter | Type | Meaning |
|---|---|---|
| `path` | string, required | The file to read. |
| `from_line` | int | The first line, 1-based. |
| `to_line` | int | The last line, inclusive. |

### `write`

| Parameter | Type | Meaning |
|---|---|---|
| `path` | string, required | The file to write. |
| `text` | string, required | The content. |
| `append` | bool | Append instead of truncating. |

### `edit`

| Parameter | Type | Meaning |
|---|---|---|
| `path` | string, required | The file to edit. |
| `old` | string, required | The substring to replace. |
| `new` | string, required | The replacement. |
| `all` | bool | Replace every match. |

### `bash`

| Parameter | Type | Meaning |
|---|---|---|
| `cmd` | string, required | The command line. |
| `cwd` | string | The working directory. |
| `env` | string | Environment variables, `KEY=VALUE` one per line. |

### `grep`

| Parameter | Type | Meaning |
|---|---|---|
| `pattern` | string, required | The substring to look for. |
| `path` | string | The root directory to search. |
| `ignore_case` | bool | Case-insensitive matching. |
| `max_results` | int | The most matches to return. |

### `find`

| Parameter | Type | Meaning |
|---|---|---|
| `name` | string, required | The substring to look for in the entry names. |
| `path` | string | The root directory to walk. |
| `max_results` | int | The most paths to return. |

### `ls`

| Parameter | Type | Meaning |
|---|---|---|
| `path` | string | The directory to list. |
| `all` | bool | Include the hidden entries. |

### `agent`

| Parameter | Type | Meaning |
|---|---|---|
| `agent_id` | string, required | The child agent to run. |
| `prompt` | string, required | The prompt for the child agent. |

### `skill`

| Parameter | Type | Meaning |
|---|---|---|
| `name` | string, required | The skill directory name. |
| `args` | string | The user arguments appended to the skill body. |

### `web`

| Parameter | Type | Meaning |
|---|---|---|
| `url` | string, required | The target URL. https only. |
| `method` | string | The HTTP method. Defaults to GET. |
| `body` | string | The request body. |

### `ask`

`ask` takes no named parameters of its own. It takes a `questions` array, and
each question has an `id`, a `header`, a `question`, an `allow_other` flag and
an `options` array. Each option has a `label` and an optional `description`.

## The `subagent` tool

With subagents enabled, the model also has `subagent`, which runs one agent on
one task in its own context, and `bg_wait`, which collects the answers of
agents in the background. The agents are the Markdown definitions of your
profile and project.

| Parameter | Type | Meaning |
|---|---|---|
| `agent` | string, required | The name of the agent. `{"action":"list"}` lists the names. |
| `task` | string, required | The task. The agent knows nothing else. |
| `model` | string | A model or a tag in place of the agent's own. |
| `async` | bool | Return a job id at once. `bg_wait` collects the answer. |
| `timeoutMs` | int | The run's deadline. 1800000 is the default and the maximum. |
| `worktree` | bool | Run the agent in a git worktree of its own. |

`toolBudget`, `usageBudget` and `checkpointBeforeDeadlineMs` set further
limits.

### An agent in its own worktree

With `"worktree": true` the agent works in a new git worktree, on a new branch
from your HEAD. Several agents can change the same files at once, and your own
files stay as they are. Nothing is merged for you.

```text
pz -p "Call subagent with agent scout, worktree true and the task: fix the typo in README.md and commit it"
```

The worktree is `.worktrees/subagent-1` in your repository, and its branch is
`worktree/subagent-1`. A name that is taken gets a number behind it:
`subagent-1-2`. `dir` and `branchPrefix` in `.pi/worktree.json` change the
folder and the branch's prefix. The agent starts in the top folder of the
worktree, also when you started pz in a subfolder.

The result of the agent, from `subagent` or from `bg_wait`, names what it
left:

```text
Worktree: subagent-1 (/home/me/repo/.worktrees/subagent-1)
Branch: worktree/subagent-1 (from b0cd72b8207a0ad694649f9ab4d17daba07e120b)
Worktree kept: it has changes (nothing was merged).
Commits: 68a7fd7 Fix a typo
Files: README.md, notes.txt
Parent had 2 uncommitted path(s); those changes are not in the worktree.
```

| Line | Meaning |
|---|---|
| `Worktree` | Its name and its folder. |
| `Branch` | The branch, and the commit it started from. |
| `Commits` | What the agent committed, the newest first. At most 50 are named. |
| `Files` | What it changed, committed or not. At most 100 are named. |
| `Parent had ...` | The worktree starts from your last commit. Changes you have not committed, new files included, are not in it. The line is missing when there were none. |

**What stays and what goes.** When the agent ends, a worktree with a commit or
a changed file stays. One without is removed, and its branch with it. Files
that git ignores do not count, and they go with the worktree. It makes no
difference how the agent ended: it answered, it failed or ran out of time, you
stopped it, or you quit pz.

If pz itself is killed, nobody is left to tidy up, so the worktree stays with
or without changes, and the agent may still end the command it runs. Ctrl+C in
the print and json modes does the same. The next session leaves the worktree
alone and takes another name.

`git worktree list` shows every worktree of the repository. To take the work
over and clean up:

```text
git merge worktree/subagent-1
git worktree remove .worktrees/subagent-1
git branch -d worktree/subagent-1
```

Git refuses to remove a worktree with changes that are not committed. Inside
pz, `/worktree-list` and `/worktree-destroy subagent-1` do the same, and
`/worktree-destroy` also refuses while a commit is neither merged nor pushed.
In a Pi profile these commands need the `pi-worktree` package.

**In your `git status`.** The worktrees of agents do not show there, and `git
add -A` leaves them out. pz writes `/.worktrees/subagent-*/` into the
repository's `.git/info/exclude` for that, which is not committed. It writes
nothing when your repository ignores the folder already.

**When it is refused.** The agent does not start, and the answer says why:

```text
subagent: `worktree: true` was refused: not inside a git repository.
```

The same goes for a repository without a commit, and when git is not on
`PATH`.

## Approval

A destructive tool needs your approval before it runs, and so does a `web`
request that carries credentials or uses a method other than GET, HEAD or
OPTIONS.

The prompt reads:

```text
Run {what}? This action was derived from untrusted input.
```

with an Approve and a Deny option. A denied action does not run, and the
model is told `approval denied: ...`.

The approval is remembered for the session, so the same action is not asked
twice.

The destructive tools are `write`, `bash` and `edit`.

## The workspace

`read`, `write`, `edit`, `grep`, `find` and `ls` are confined to the
workspace. A path that points outside it, or a link that points outside it,
is refused.

`bash` runs in the workspace too, and the sensitive environment variables are
removed from the child's environment.

## The output

The output of a tool is capped at 64 KiB. A tool that produces more is
truncated, and the truncation is reported rather than silent. `bash` streams:
its output arrives while the command is still running.
