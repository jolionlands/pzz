# Keybindings

The shortcuts below are the ones pz uses on Windows. The POSIX column is the
alternative that pz accepts on a POSIX host; on Windows the first column is
the one to use.

`/hotkeys` shows this table inside pz, with the chords that your host
actually reports.

## Actions

| Action | Windows | POSIX |
|---|---|---|
| Start or finish local dictation (configurable) | Alt+M | Alt+M |
| Cycle to the next model | Ctrl+P | Ctrl+P |
| Cycle to the previous model | Alt+P | Shift+Ctrl+P |
| Open the model selector | Ctrl+L | Ctrl+L |
| Toggle the tool output | Ctrl+O | Ctrl+O |
| Toggle the thinking blocks | Ctrl+T | Ctrl+T |
| Cycle the thinking level | Shift+Tab | Shift+Tab |
| Cycle the [permission mode](permission-modes.md#in-the-terminal): ask, accept edits, full | Alt+A | Alt+A |
| Queue a follow-up message | Ctrl+Q | Alt+Enter |
| Restore the queued messages | Alt+Q | Alt+Up |
| Copy the message to the clipboard | Ctrl+X | Ctrl+X |
| Paste an image from the clipboard | Alt+V | Ctrl+V |
| Open the external editor | Ctrl+G | Ctrl+G |
| Undo | Ctrl+Z | Ctrl+Z |
| Redo | - | Ctrl+Shift+Z |
| Jump to the previous prompt | Ctrl+Up | Shift+Ctrl+Up |
| Jump to the next prompt | Ctrl+Down | Shift+Ctrl+Down |
| Search the transcript | Ctrl+F | Shift+Ctrl+F |

Three of these differ on Windows for a reason:

- **Cycle to the previous model** is Alt+P on Windows, because Windows
  Terminal cannot report Shift+Ctrl+P. Alt+P also works on POSIX.
- **Queue a follow-up message** is Ctrl+Q on Windows, because Alt+Enter does
  not survive the ConPTY key mapping. Ctrl+Q also works on POSIX.
- **Paste an image from the clipboard** is Alt+V on Windows, because the
  terminal takes Ctrl+V for its own paste. Ctrl+V also works on POSIX.

**Cycle the permission mode** works during a turn too, and counts from its next
tool call. Like every Alt shortcut it needs the Option key to send Alt (Meta) in
a macOS terminal. Start pz with `--permission-mode` where that is not possible.

**Redo** has no Windows chord. Ctrl+Shift+Z needs a terminal that speaks the
Kitty keyboard protocol, and pz does not advertise it when the terminal does
not report that protocol.

**Search the transcript** is Ctrl+F on Windows. On POSIX the chord is
Shift+Ctrl+F, which also needs the Kitty protocol.

## The editor

| Keys | Action |
|---|---|
| Enter | Submit the message. During a turn, queue a steering message ahead of follow-ups. |
| Esc | Close the active picker. At the composer, stop a running turn or clear idle input. |
| Ctrl+C | Clear the input; quit when the input is already empty. |
| Ctrl+D | Quit, when the input is empty. |
| Up / Down | The input history. |
| Ctrl+R | Search previous prompts and bring a match back for editing. |
| Left | Open the command center when the composer is empty. While editing, move the cursor left. |
| Ctrl+A | Move to the start of the line. |
| Ctrl+E | Move to the end of the line. |
| Ctrl+J | Insert a newline. |
| Ctrl+K | Delete to the end of the line. |
| Ctrl+U | Delete the whole line. |
| Ctrl+W | Delete the word backward. |
| Alt+D | Delete the word forward. |
| Ctrl+Y | Paste from the kill ring. |
| Alt+Y | Cycle the kill ring. |
| Ctrl+] | Jump to a character. |
| Alt+B, Ctrl+Left | Move the word left. |
| Alt+F, Ctrl+Right | Move the word right. |

**Search previous prompts** with Ctrl+R. Type or paste a case-insensitive
substring to search the same in-memory list as Up and Down, newest first.
This list can include local commands and prompts from earlier sessions in
the same pz process. Search never reads saved session files. pz excludes
`/login` from history and hides its arguments in the transcript. The command
can still be visible on screen while you edit it.

Ctrl+R or Up cycles to an older match. Down cycles to a newer one.
Backspace removes a character and Ctrl+U clears the query. Queries are limited
to 512 UTF-8 bytes. If input exceeds the limit, Backspace dismisses the warning.
Enter replaces your draft with the selected prompt for editing. Press Enter
again to submit it. Esc, Ctrl+C or Ctrl+D leaves the draft and cursor intact.
In `/resume`, Ctrl+R still renames the selected session.

The editor keeps `/login` local. Finish or clear a login draft before using
Alt+Up to edit queued messages. If you stop a running turn with messages
pending, pz clears the login draft before it restores those messages.
An ordinary pasted draft is restored in full.

In the command center, Up and Down select sessions and Enter opens the selection.
Press `n` to start a new session. Enter on **Start session here** uses the displayed folder.
Select a folder or `..` and press Enter to browse, or press `p` to enter a path.
Esc returns from path entry to the folder picker and from the picker to the session list.
Tab changes the status filter. Type `/` to search titles, project paths and
message previews. Ctrl+G switches between the current project and all projects
in the session store, including while searching.
Live terminals appear while saved histories load. Reopening a view shows its
last completed list while PZ checks the disk for changes.

Right opens full-width details. Esc closes details, clears an active search, or
returns from the list to the composer. Ctrl+C returns directly to the composer
from any command-center view. Press `?` from the list for dashboard shortcuts.

**Needs you** means a PZ terminal is waiting for an answer or approval.
**Working** means a turn is running, **Ready** means its terminal is open, and
**Saved** means only the transcript is available. Enter on a live session focuses
its dedicated Windows console when available. For terminal tabs, PZ shows the
owner PID. Terminals started with `--no-session` stay private.

## The mouse

Scrolling with the mouse scrolls the transcript. The mouse only reports
because the renderer asks the terminal for mouse reports.

Page Up and Page Down scroll the transcript by half a page.

## Input syntax

Three things in the editor are not plain text:

```text
!cmd           Run bash (include)
!!cmd          Run bash (exclude)
/              Commands
```

## Rebinding

In `/keys`, select an action and press Enter. Press R to restore the
selected action’s default.

- **Dictation shortcut** defaults to Alt+M. Open it directly with
  `/voice key` or press K in `/voice`. Choose Alt+M, Alt+I, Alt+S, F5 through
  F8, or Off with the arrow keys and Enter. Pressing a listed shortcut
  saves it immediately. Off keeps `/voice record` available.
- **Open command center** defaults to Left and **Stop running turn**
  defaults to Esc. Press F5 through F8 to rebind either one.

Each action needs a different shortcut. The subagent list uses the first
available key in the order F6, F7, F8, F5. If your terminal or keyboard
reserves a key, choose another. In a classic terminal, Alt plus a letter
can look like Esc followed immediately by that letter.

pz saves these choices in `~/.pz/keybindings.json` or, when using a Pi
profile, in `pz-keybindings.json` inside the profile directory. Use
`/hotkeys` to see the active shortcuts.
