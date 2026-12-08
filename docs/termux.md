# Termux

**pz has no Android support.** This page is the deliberate N/A.

## What pi has

pi runs on Android through Termux, a terminal emulator and a Linux environment
for Android. pi's page gives the Termux and Termux:API installation, the
`termux-clipboard-set` and `termux-clipboard-get` integration, and an example
`AGENTS.md` that describes the Termux environment to the model.

## What pz has

Nothing here. pz is a desktop harness, built for Windows first.

- There is no Android build and no Termux procedure.
- There is no `termux-clipboard-set` or `termux-clipboard-get` integration.
  The clipboard is the operating system's clipboard, reached through the
  terminal's own reporting.
- There is no image paste from the clipboard on a POSIX host either: the
  paste chord needs a terminal that reports an image.

pz is one static executable, so in principle a Termux user could cross-compile
it. The build takes a target:

```bash
zig build -Dtarget=aarch64-linux-android
```

That is a build command, not a supported configuration. pz links libc on
every target, and the parts that talk to the platform, the terminal, the
clipboard and the process tree, are written for the desktop platforms. Do not
expect a Termux build to work without work.

## The workaround

Use pz from a desktop machine, over the network, and keep the repository
where it belongs. The `--mode rpc` line protocol is the way to drive a pz
that runs somewhere else. See [RPC mode](rpc-mode.md).

## The rule

A pz page never describes a setup pz does not support. This page is the
record of that rule being applied.
