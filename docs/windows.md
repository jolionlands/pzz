# Windows

pz is built for Windows first. It is one static executable with no runtime
dependencies, and it does not need WSL, Git Bash, or a POSIX layer.

## Paths

pz speaks native Windows paths everywhere:

```powershell
pz --session "C:\Users\me\project\.pz\sessions\s1.jsonl"
pz --skill "C:\Users\me\skills"
```

The context files are found by walking up the directory tree from the working
directory, exactly as on POSIX. The separator does not matter to pz; it
accepts both `\` and `/`.

The `~` in a path is the user home directory, `%USERPROFILE%` on Windows.

## The shell

The `bash` tool runs a command through the shell pz resolves for the host.
On Windows pz looks for, in order:

1. `bash.exe` on `PATH`, skipping the entries under `SystemRoot` (the WSL
   launcher there is not the Git for Windows bash).
2. The Git for Windows default install locations.
3. `powershell.exe` on `PATH`.
4. The Windows PowerShell under `%SystemRoot%\System32\WindowsPowerShell\v1.0`.

On POSIX the shell is `/bin/bash -lc`.

The `!command` and `!!command` syntax, and the `bash` tool itself, go through
the same path.

`--provider-cmd <CMD>` and the `!command` form of an `apiKey` in
`models.json` are also run through the resolved shell.

## Process termination

A shell command that overruns its timeout is stopped in two steps: the child
process group gets a break signal first, and it is terminated if it does not
exit. On Windows the child is created in its own process group so that the
whole tree can be signalled, not just the shell.

## The environment

pz reads the process environment directly. On Windows it reads the PEB block;
on POSIX it reads the libc `environ`. The values are not copied, so an
environment variable that changes between two reads is read twice.

The sensitive variables are removed from the environment of a sandboxed child:
`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `PZ_API_KEY`, `PZ_AUTH_TOKEN`,
`AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `GITHUB_TOKEN`, `GH_TOKEN`,
`GITLAB_TOKEN`, `NPM_TOKEN`, `DOCKER_AUTH_CONFIG`, `KUBECONFIG` and
`SSH_AUTH_SOCK`.

## Path rules

A session id may hold the letters, the digits, `.`, `_` and `-`, and it must
start and end with a letter or a digit. Anything else is refused, so a
session id can never become a path.

## The home directory

`%USERPROFILE%` is the home directory. pz stores its state under
`%USERPROFILE%\.pz`:

```text
%USERPROFILE%\.pz\
  settings.json
  auth.json
  models.json
  packages\
    packages.json
  mcp-trust.json
  policy-state.json
  sessions\
  audit_spool\
  AGENTS.md
```

## The self-update

`pz update self` replaces the running `pz.exe`. Windows does not let a
running image be renamed over, because the loader has it mapped and holds a
handle that refuses the delete access a rename needs. pz does it in three
steps instead:

1. The images that earlier updates left behind are swept away.
2. The live executable moves aside, to a name of its own:
   `.pz-old-<pid>-<timestamp>.exe`.
3. The new bytes take the freed name.

The old image is still mapped by the process that is running, so it cannot be
deleted yet. The next update deletes it, because the process that mapped it
has exited by then.

On POSIX the new bytes are renamed over the executable in one step.

## POSIX notes

pz also builds and runs on POSIX. The differences are listed on the other
pages: [Keybindings](keybindings.md) for the chords, [Terminal setup](terminal-setup.md)
for the terminal, and [Security](security.md) for the sandbox.

On POSIX the sandbox uses `sandbox-exec` on macOS. On Windows there is no
equivalent, so the sandboxing there is the environment scrubbing and the
process-group isolation described above.
