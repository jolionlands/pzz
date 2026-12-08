# Shell aliases

**pz has no `shellCommandPrefix` setting.** This page is the deliberate N/A:
it says what pi does, what pz does instead, and how to get the same effect.

## What pi has

pi runs bash in non-interactive mode, which does not expand aliases by
default. pi's answer is a setting:

```json
{
  "shellCommandPrefix": "shopt -s expand_aliases\neval \"$(grep '^alias ' ~/.zshrc)\""
}
```

The prefix is prepended to every shell command.

## What pz does

pz has no such setting. The key is read, because a settings file written by
pi may carry it, and it is kept as it was written, but pz does nothing with
it: no shell command is ever prefixed.

The shell is invoked with the profile and the rc file turned off:

| Host | The invocation |
|---|---|
| POSIX | `bash --noprofile --norc -c <command>` |
| Windows | `powershell -NoProfile -NonInteractive -Command <command>` |

So your aliases are not defined in the shell that pz starts, and they are not
expanded.

That is deliberate. A shell that reads a profile file for every command is a
shell that runs whatever that file does, on every command, without asking.
pz does not read your profile.

## The ways to get the same effect

### Write the command out

The alias is usually a shorthand for a longer command. The model can be told
the long form:

```markdown
# AGENTS.md

- Use `pnpm run build` for a build. Do not use `pb`.
- Use `git status` for the status. Do not use `gs`.
```

### Use a wrapper on the PATH

Put a small script in a directory that is on the `PATH` of the shell pz
starts. A script is a program, not a profile, and it is explicit about what
it does.

### Use the model's own tooling

`AGENTS.md` is read at startup and on `/reload`, so a change to it takes
effect without a restart. See [Quickstart](quickstart.md).

### The Windows note

On Windows the shell is PowerShell, and PowerShell has profiles rather than
aliases. A function you define in `$PROFILE` is not defined either, for the
same reason. Put a `.ps1` on the `PATH`, or write the command out.

## The rule

A pz page never describes a setting pz does not have. This page is the
record of that rule being applied.
