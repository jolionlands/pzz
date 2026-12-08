# Containerization

**pz does not run your commands in a container.** This page is the deliberate
N/A: it says what pi does, what pz does instead, and where pz's own
sandboxing stops.

## What pi has

pi can drive a container runtime: Docker, Podman, or a VM sandbox. The
command the model asks for runs inside that sandbox, and the sandbox's
filesystem and network are the boundaries.

## What pz has

pz sandboxes itself, in three layers, and does not ask for a container
runtime. There is no Docker socket, no Podman socket, and no VM.

### The workspace

The file tools are confined to the workspace. A path outside it is refused,
and so is a link that points outside it. On Windows the open goes through a
handle that checks the final path, so a hard-linked leaf or a reparse point
cannot be used to write out of the workspace.

### The shell sandbox

On macOS the `bash` tool runs under `sandbox-exec` with a profile that
allows the workspace and denies the rest of the file system, the process
execution outside it, and the network.

On Windows there is no `sandbox-exec`. The command runs in the resolved
shell, inside the workspace, with the scrubbed environment, and the child is
created in its own process group so that the whole tree can be stopped when
the timeout runs out.

### The environment scrub

These never reach a child process:

`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `PZ_API_KEY`, `PZ_AUTH_TOKEN`,
`AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `GITHUB_TOKEN`, `GH_TOKEN`,
`GITLAB_TOKEN`, `NPM_TOKEN`, `DOCKER_AUTH_CONFIG`, `KUBECONFIG`,
`SSH_AUTH_SOCK`.

## What that means in practice

On Windows a command that pz runs has the same rights as the user who
started pz. The workspace confinement applies to the file tools; the `bash`
tool's own command can reach outside it, because there is no OS-level
sandbox there to stop it.

If you need a hard boundary on Windows, run pz inside a container or a VM
yourself and point it at that workspace. pz does not do it for you, and it
does not pretend to.

## The other controls

- The approval prompt asks you before a destructive tool runs.
- The signed policy can deny a path, a tool, or a kind of tool, and can lock
  the settings files, the environment and the flags off entirely.
- `--offline` removes the network, except for the model endpoint.

See [Security](security.md) for all of them.
