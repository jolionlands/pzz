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
