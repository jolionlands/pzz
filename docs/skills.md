# Skills

A skill is a named body of instructions that the model can load into its
context when it is needed. A skill is a directory with one file in it:
`SKILL.md`.

## Where the skills live

| Directory | Scope |
|---|---|
| `~/.pz/skills/<name>/SKILL.md` | Yours, for every project. |
| `.pz/skills/<name>/SKILL.md` | The project's, relative to the working directory. |

A project that is not trusted contributes no skills of its own.

Extra directories can be added for one run:

```powershell
pz --skill "C:\path\to\skills"
pz --skill "C:\path\to\one-skill\SKILL.md"
```

`--no-skills` turns the discovery and the loading off, including the skills
named with `--skill`.

The `resources.skills` setting adds directories to the same list for every
run; see [Settings](settings.md).

## The format of a skill

```markdown
---
name: code-review
description: Review a diff for correctness and style
---

# Code review

You are reviewing a change. Read the diff first.

1. Check the correctness of every hunk.
2. Check that the tests cover the change.
3. Report the findings, most severe first.
```

The file starts with a `---` fence, then the frontmatter, then another `---`
fence, then the body. The body is the text that goes into the model's
context.

### The frontmatter keys

| Key | Meaning |
|---|---|
| `name` | The name of the skill. Defaults to the directory name. |
| `description` | What the skill is for. This is what the model reads when it decides whether to load the skill. |
| `disable-model-invocation` | When `true`, the model may not call the skill. The user reaches it with `/skill:<name>`. |
| `user-invocable` | When `false`, the skill is the model's alone. Absent means `true`. |

Both spellings of the last two keys are read: `disable-model-invocation` and
`disable_model_invocation`, `user-invocable` and `user_invocable`.

A frontmatter block larger than 4 KiB is refused. A file larger than 64 KiB is
refused.

A file whose frontmatter does not parse is an error. pz does not quietly skip
a skill it could not read: a run that cannot read a skill must say so.

## Using a skill

The model loads a skill with the `skill` tool, by its directory name. The
description is what tells the model when to do that.

The user reaches a skill with a slash command:

```text
/skill:code-review
```

Each skill is registered as a `/skill:<name>` command when
`resources.enableSkillCommands` is true, which is the default. Set it to
false to turn the commands off and leave the skills to the model.

A skill that says `user-invocable: false` has no command.

## The skill body

The body is the instruction text. It may hold supporting files next to it:
a skill directory can carry a `reference.md`, a template, a script. The model
reads them by path when the body tells it to.

The `args` parameter of the `skill` tool appends the user's arguments to the
skill body, which is how a skill takes an argument.
