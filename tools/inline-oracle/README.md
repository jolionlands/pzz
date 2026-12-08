# The inline renderer oracle (IR-2, oracle half)

`gen.mjs` runs **Pi 1.4.0's own `TuiMainScreen`** (`pi-tui/dist/tui-main-screen.js`)
against a fake terminal object and records, byte for byte, what Pi writes for
every frame of every scenario. The recorded bytes are the goldens that IR-2's
Zig tests compare pz's `MainScreen` against.

Nothing inside Pi's renderer is stubbed, re-implemented or second-guessed: the
goldens *are* Pi's bytes.

## Regenerating

```sh
node tools/inline-oracle/gen.mjs          # write the goldens
node tools/inline-oracle/gen.mjs --check  # fail if the checked-in goldens differ
node tools/inline-oracle/gen.mjs --keep   # keep the scratch tree for debugging
```

The goldens land in `src/modes/tui/testdata/inline/<scenario>.json`, next to
`PROVENANCE.json`. The run is deterministic: the same Pi bytes and the same
scenarios produce the same files, byte for byte (`node tools/inline-oracle/gen.mjs`
twice and `diff -r` the two output directories proves it).

> The plan (IR-2) names `scripts/pi_tui_golden.mjs` and
> `src/test/golden/main_screen/*.json`. This package puts the generator in
> `tools/inline-oracle/gen.mjs` and the goldens in
> `src/modes/tui/testdata/inline/`, next to the TUI code they belong to. The
> JSON shape is documented below; IR-2's Zig test loads it from there.

Node 20 or newer is required (`Intl.Segmenter`); the checked-in goldens were
produced with Node v20.19.2 on Linux.

## How Pi's sources are obtained

The Pi JavaScript is not in the worktree. It lives on the `integ-1.4` git ref
under `.pi-ref/1.4.0/pi-tui/dist`. The generator materializes it into a scratch
directory **inside the worktree** (`.inline-oracle-tmp/`), drives Pi's renderer
and removes the scratch directory again:

```sh
git ls-tree -r --name-only integ-1.4 -- .pi-ref/1.4.0/pi-tui/dist
git show integ-1.4:.pi-ref/1.4.0/pi-tui/dist/tui-main-screen.js
```

`PI_TUI_REF` overrides the ref (default `integ-1.4`).

## The one stub

`pi-tui` depends on `get-east-asian-width`, which the ref does not ship.
`stubs/get-east-asian-width/` is copied next to the materialized sources. Its
range tables are the ones Pi 1.4.0 itself carries in
`pi-coding-agent/dist/bundle/chunks/chunk-T726RZZU.js`, so the widths it
reports are Pi's widths:

* `eastAsianWidth(cp)` -> `2` for Wide (W) and Fullwidth (F) code points, `1`
  otherwise. Ambiguous (A) characters are narrow, exactly as in Pi.
* `isFullWidth(cp)`, `isWide(cp)`, `isAmbiguous(cp)` -> predicates.

Only `eastAsianWidth` is called by `pi-tui/dist/utils.js`; the goldens use
ASCII and the CJK ideographs where every implementation agrees on width 2.

## The golden format

One JSON object per scenario:

```json
{
  "scenario": "change_last_line",
  "description": "The last line changes: only that row is rewritten (ESC[2K + text).",
  "pi_version": "1.4.0",
  "cols": 20,
  "rows": 5,
  "show_hardware_cursor": false,
  "full_redraws": 1,
  "steps": [
    {
      "op": "render",
      "cols": 20,
      "rows": 5,
      "lines": ["a", "b", "c"],
      "cursor": null,
      "show_hardware_cursor": false,
      "full_redraws": 1,
      "out": "\u001b[?2026ha\u001b[0m\u001b]8;;\u0007..."
    }
  ]
}
```

* `out` is the exact byte string Pi wrote during that step, as a JSON string
  (escape bytes are `\u001b`).
* `lines` are the raw document lines, **without** the cursor marker.
* `cursor` is `{"row": r, "col": c}` (0-based) or `null`.
* `full_redraws` is Pi's `fullRedrawCount` after the step. Pi counts the first
  frame as a redraw too, so it is `1` after one frame.

How to replay a step against pz's `MainScreen`:

| `op` | what the replay does |
|------|----------------------|
| `render` | set the document to `lines`, put the cursor at `cursor`, render |
| `resize` | set the terminal to `cols` x `rows`, render the current document |
| `force` | reset the render state (`forceRedraw`), render |
| `hardware_cursor` | turn the hardware cursor on, render |
| `stop` | stop the screen |

The bytes written must equal `out` exactly.

Two details pz has to reproduce for the bytes to line up:

* every rendered line ends with `ESC[0m ESC]8;; BEL` (Pi's `applyLineResets`),
  which is why the goldens show that suffix on every line;
* the cursor column is computed from the text *before* the cursor marker
  (`ESC _pi:c BEL`), so pz must know the cursor column the same way Pi does.

`error` appears on a step where Pi itself threw (only `long_lines` does); the
message is Pi's, with the crash-log path replaced by `<logdir>`.

## The scenarios

| scenario | what it pins |
|----------|--------------|
| `first_frame` | first render of N lines: no clear, no scrollback wipe |
| `change_last_line` | the last row changes: `ESC[2K` + the new text |
| `append_lines` | four rows appended past the height, then one more (the append path) |
| `change_in_viewport` | a row inside the viewport changes: walk up, rewrite one row |
| `change_above_viewport` | a row above the viewport changes: `ESC[2J ESC[H ESC[3J` and replay |
| `shrink_content` | content shrinks: leftover rows blanked with `ESC[2K`, no redraw |
| `shrink_below_viewport` | the new last row moves above the viewport: full clear and replay |
| `width_change` | the width changes: full clear and replay |
| `height_change` | the height changes: full clear and replay |
| `long_lines` | a row wider than the terminal: Pi throws when the diff path rewrites it |
| `cursor_placement` | the editor row carries the cursor: `ESC[2A ESC[3G`, then one rewritten row |
| `stop_exit` | `stop()`: a space, a cursor-down, `CR LF`, `ESC[?25h` |
| `sync_markers` | every written frame is wrapped in `ESC[?2026h` / `ESC[?2026l` |
| `streaming_20_frames` | twenty incremental frames, one appended row each |
| `force_redraw` | a forced redraw resets the state, so the next frame is a full replay |
| `empty_document` | an empty document, then content: written **without** a clear |
| `menu_grow_close` | the slash menu opens (append path) and closes (deletion path) |
| `insert_above_editor` | a chat row is inserted above the editor: everything below is rewritten |
| `show_hardware_cursor` | with the hardware cursor shown: `ESC[3G` and `ESC[?25h` |

The traces agree with the oracle traces in
`docs/ux/2026-11-03-inline-renderer-plan.md` (section 1.4 and Appendix B), step
for step.

## What the goldens say that the plan does not

* **A frame that changes nothing is not wrapped in the synchronized-output
  markers.** It writes only the cursor placement (`ESC[<col>G`) and
  `ESC[?25l` (`sync_markers`, step 1).
* **The `extraLines > height` fallback of the deletion branch is unreachable.**
  Pi keeps `previousViewportTop + previousHeight >= previousLines.length`, so a
  deletion that large always moves the target above the viewport top first, and
  that branch (`shrink_below_viewport`) is the one that fires. pz should still
  port the fallback, but no golden can reach it. (Checked by fuzzing Pi's own
  renderer: 24000 random frames over random edits, appends, deletions and
  resizes never violated the invariant and never reached the branch.)
* **A row wider than the terminal is rendered by a full frame and throws when
  the differential path rewrites it.** The crash path stops the screen first
  (`" "`, cursor-down, `CR LF`, `ESC[?25h`) and the half-built frame is
  discarded, because Pi's bounded writer flushes only at the end of the batch
  (`long_lines`).
* **An empty document followed by content is written without a clear**, because
  Pi's "first render" branch only looks at `previousLines.length`
  (`empty_document`).
* **`fullRedraws` counts the first frame.** A scenario that never redraws still
  reports `1`.
