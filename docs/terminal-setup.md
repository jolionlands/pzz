# Terminal setup

pz is a terminal program. It draws a full-screen interface, reads keys, and
needs a terminal that can report what it is.

This page is Windows-first. The POSIX notes come last.

## What pz needs

| Feature | Needed for | Without it |
|---|---|---|
| True colour | The theme colours | pz falls back to the 16 ANSI colours |
| The Kitty keyboard protocol | Redo (Ctrl+Shift+Z) and, on POSIX, Shift+Ctrl+F | Those two chords are not advertised |
| A terminal image protocol | Inline images | Images are shown as a placeholder |
| Mouse reporting | Scrolling with the mouse | Scroll with Page Up and Page Down |
| Desktop notifications (OSC 777, 9 or 99) | Hearing of the end of a long turn in another window | Set [`notify`](settings.md#notify) to `"bell"` |
| Focus reporting | No notification while you look at pz | pz notifies in either case |

None of these is required to run pz. A plain console works; it just looks
plainer and binds fewer keys.

## Windows Terminal

Windows Terminal is the recommended host. It reports true colour, it supports
the Kitty keyboard protocol, it does not take Ctrl+V away from the
application, and it speaks Sixel, so a picture pasted from the clipboard is
drawn in the transcript.

Two chords are Windows-specific because of it:

- **Cycle to the previous model** is Alt+P, not Shift+Ctrl+P. Windows Terminal
  cannot report Shift+Ctrl+P.
- **Paste an image from the clipboard** is Alt+V, not Ctrl+V. Windows Terminal
  takes Ctrl+V for its own paste.

The full table is in [Keybindings](keybindings.md).

## Windows console host

The classic conhost works, but it reports a smaller colour range and no
Kitty protocol. Expect fewer colours and no Redo chord.

ConPTY (the Windows Terminal backend, and the one behind VS Code's terminal)
does not carry Alt+Enter reliably, which is why the follow-up chord is Ctrl+Q
on Windows.

## Setting the colour depth

pz answers the colour-depth question the way Pi's chalk does (`supports-color`),
and the order matters:

1. `NO_COLOR` (any value) and `FORCE_COLOR` (`0` off, `1` sixteen colours, `2`
   the 256-colour cube, `3` 24-bit) decide first, and they win.
2. On Windows the **console's build number** answers next: Windows 10 build
   14931 and up has 24-bit colour, 10586 and up the 256-colour cube. A Windows
   Terminal and a ConPTY are therefore truecolor with no `COLORTERM`, and a
   `TERM` a shell exported on the way in does not downgrade them.
3. `COLORTERM`, `TERM_PROGRAM` and `TERM` answer on every other host.
   `truecolor` and `24bit` in `COLORTERM` mean 24-bit colour.

A terminal that says nothing at all is assumed to have 24-bit colour, so a
terminal that does advertise something else is worth setting:

```powershell
$env:COLORTERM = "truecolor"
$env:FORCE_COLOR = "3"
```

`TERM=dumb` turns the colour off, as it does for Pi.

## The Kitty keyboard protocol

pz asks the terminal whether it speaks the Kitty keyboard protocol and adapts
the advertised chords to the answer. Nothing has to be enabled by hand.

A terminal that does not answer is treated as a terminal that does not speak
it: the Kitty-only chords are then left out of the `/hotkeys` screen rather
than shown and ignored.

## Inline images

pz detects the terminal image protocol from the environment:

| Variable | Protocol |
|---|---|
| `KITTY_WINDOW_ID` set | Kitty |
| `TERM=xterm-kitty` | Kitty |
| `TERM_PROGRAM=WezTerm` | Kitty |
| `TERM_PROGRAM` or `LC_TERMINAL` naming iTerm | iTerm |
| `TERM_PROGRAM=Windows_Terminal` | Sixel |
| `WT_SESSION` or `WT_PROFILE_ID` set | Sixel |

Windows Terminal speaks Sixel, and has spoken it since version 1.22, so a
picture pasted from the clipboard is drawn in the transcript there. Windows
Terminal does not speak the Kitty graphics protocol, so the two do not
overlap. Kitty, iTerm2 and WezTerm are unchanged.

A terminal that reports none of these gets a placeholder instead of a
picture.

## POSIX notes

On a POSIX host the POSIX column of [Keybindings](keybindings.md) applies:
Alt+Enter queues a follow-up, Alt+Up restores the queued messages,
Ctrl+Shift+F searches the transcript, and Ctrl+V pastes an image.

A POSIX terminal that speaks the Kitty protocol also gets Ctrl+Shift+Z for
Redo.

See also [tmux](tmux.md) and [Termux](termux.md) for the POSIX-specific
advice, and [Windows](windows.md) for what is different on Windows.
