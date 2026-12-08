# Prompt templates

A prompt template is a markdown file that becomes a slash command. The file's
name, without its extension, is the command: `review.md` is the `/review`
command.

## Where the templates live

| Directory | Scope |
|---|---|
| `~/.pz/prompts/*.md` | Yours, for every project. |
| `.pz/prompts/*.md` | The project's, relative to the working directory. |

A project that is not trusted contributes no templates of its own.

Extra directories can be added for one run:

```powershell
pz --prompt-template "C:\path\to\prompts"
pz --prompt-template "C:\path\to\one.md"
```

`--no-prompt-templates` turns the discovery and the loading off.

The `resources.prompts` setting adds directories to the same list for every
run; see [Settings](settings.md).

## The format of a template

```markdown
---
description: Review a file
argument-hint: <file>
---

Review the file `$1` and report the problems you find.

The user asked for: $ARGUMENTS
```

The file starts with a `---` fence, then the frontmatter, then another `---`
fence, then the body. The body is the text that is sent to the model.

### The frontmatter keys

| Key | Meaning |
|---|---|
| `description` | What the command does. Shown in the command list. |
| `argument-hint` | The hint for the arguments, for example `<file>`. |

Both `argument-hint` and `argument_hint` are read.

A template file larger than 256 KiB is refused.

## The placeholders

| Placeholder | Meaning |
|---|---|
| `$1` .. `$9` | The positional arguments. |
| `$@`, `$ARGUMENTS` | All the arguments, joined by a space. |
| `${1}` | The same argument, with a fallback form: `${1:-fallback}`. |
| `${@}`, `${@:-fallback}` | All the arguments, with a fallback form. |
| `${@:2}`, `${@:2:3}` | A slice of the arguments, counted from 1. |
| `$$` | A literal `$`. |

```markdown
---
description: Compare two files
argument-hint: <a> <b>
---

Compare `$1` with `$2`. The full request was: $ARGUMENTS
```

```
/compare src\a.ts src\b.ts
```

## The name

A template may not shadow a built-in command. A template called `model.md` is
never reached by `/model`: the built-in command wins.

When two templates have the same name, the one from the user directory wins:
your own template is the one the command reaches.

## Where the templates are listed

pz does not currently list the prompt templates in the TUI. `/help` lists the
built-in commands only. The `description` frontmatter is parsed and kept, so
the name and the description of a template are available to the program, but
there is no screen that shows them yet.

The skill commands, which are the same idea applied to the skills, do appear:
see [Skills](skills.md).

## Errors

A file that was named directly and holds no template is an error: you asked
for that one by name. A file inside a directory that holds no template is
skipped, because a directory may hold other files.
