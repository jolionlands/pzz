# Pi CLI attachment oracle (CORE-05 B1)

From the worktree root:

```sh
.parity-notes/oracle/node tools/pi_attachment_oracle/oracle.mjs
```

The script requires Node **25.9.0** and the installed Pi **0.85.1**, then calls its
modular `processFileArguments` and `buildInitialMessage`. It writes ten bounded
cases to `src/test/pi_attachment_cases.json`; `fixtures/` is generated/ignored.
No bundled source is used. PNG fixtures have valid CRCs and compressed pixels.
Only temporary-directory prefixes are normalized to `<cwd>/`.

Pinned output: 10 cases, 3 image parts, SHA-256
`e4579707087bb2e967ba9df92aa73858f59d4330cd4c33ed921cbb91e5e2f646`.
The Zig replay snapshots the combined text **and** image parts against these
captured values, rather than deriving expected output from pz.

Cases cover BOM/CRLF/order/stdin joins, binary lossy UTF-8/NUL, empty and BOM-only
files, unchanged images, mixed files, extension spoofing, an image header without
dimensions, literal embedded `@`, and a BMP-header integer-overflow adversary.
Absolute paths and Windows drive case replay the unchanged-image case too.

The macOS replay injects only the byte reader because the existing product path
guard links Linux-only `statx`. On Windows it uses `file_args.expand` and the real
guarded reader. A separate runtime fixture tests print, JSON and the shared
TUI/RPC `TurnCtx`, including its no-command-line-files branch.

This is a formatting/decoding oracle, **not** full image/path parity: Photon
resize/conversion, EXIF, full malformed-image validation, settings-driven image
processing, file-URL/screenshot/NFD aliases, unbounded text files and Pi's
filesystem error wording are not implemented here. pz's existing path floor and
resource caps remain; unsupported BMP conversion fails by name rather than
silently attaching unsupported bytes. See `docs/core-05a.md` for run evidence.
