# tmux

**This is POSIX-only advice.** pz is Windows-first; tmux does not run on
Windows. On Windows, use Windows Terminal or another terminal that speaks the
Kitty keyboard protocol. See [Terminal setup](terminal-setup.md).

This page is here for the POSIX users of pz.

## What pi has

pi works inside tmux, but tmux strips the modifier information from the
modified keys by default. Without a configuration, Shift+Enter and
Ctrl+Enter are indistinguishable from a plain Enter.

## What pz does

pz decodes both of the formats tmux can forward:

| Format | The sequence |
|---|---|
| The xterm `modifyOtherKeys` format | `ESC [ 27 ; <mod> ; <code> ~` |
| The CSI-u format | `ESC [ <code> ; <mod> u` |

So the same tmux configuration as pi's is the right one for pz.

## The configuration

```tmux
set -g extended-keys on
set -g extended-keys-format csi-u
```

`extended-keys-format` needs tmux 3.5 or later. Check with `tmux -V`.

With only `set -g extended-keys on`, tmux forwards the modified keys in the
xterm format:

- `Ctrl+C` becomes `ESC [ 27;5;99~`
- `Ctrl+D` becomes `ESC [ 27;5;100~`
- `Ctrl+Enter` becomes `ESC [ 27;5;13~`

With `extended-keys-format csi-u`, the same keys become:

- `Ctrl+C` becomes `ESC [ 99;5u`
- `Ctrl+D` becomes `ESC [ 100;5u`
- `Ctrl+Enter` becomes `ESC [ 13;5u`

Restart tmux fully after the change:

```bash
tmux kill-server
tmux
```

## What it fixes

Without the extended keys, the modified Enters collapse to the legacy
sequences:

| Key | Without extkeys | With `csi-u` |
|---|---|---|
| Enter | `\r` | `\r` |
| Shift+Enter | `\r` | `\x1b[13;2u` |
| Ctrl+Enter | `\r` | `\x1b[13;5u` |
| Alt+Enter | `\x1b\r` | `\x1b[13;3u` |

## Notifications

pz tells you when a long turn ends or a question waits
([`notify`](settings.md#notify)). tmux passes such a notification on to your
terminal, and tells pz whether its pane is in front, only when you allow it:

```tmux
set -g allow-passthrough all
set -g focus-events on
```

`allow-passthrough` needs tmux 3.3 or later. `all` includes panes you do not
see at the moment. Without it use `"notify": "bell"`: tmux marks the window in
its status line.

## The requirements

- tmux 3.5 or later for `extended-keys-format csi-u`.
- A terminal that supports the extended keys: Kitty, Ghostty, WezTerm, iTerm2
  or Windows Terminal.

With tmux 3.2 through 3.4, leave `extended-keys-format` out: pz reads the
xterm format too.

## The Windows note

On Windows there is no tmux, and pz's Windows chords are chosen so that they
survive the Windows Terminal key mapping. See
[Keybindings](keybindings.md).
