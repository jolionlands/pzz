# Themes

pz ships a dark and a light theme, and can load more from JSON files.

## The built-in themes

| Name | What it is |
|---|---|
| `dark` | The dark theme. The default. |
| `light` | The light theme. |

The theme follows the terminal's own appearance. pz reads `COLORFGBG`: a
background value of 8 or more means the terminal is light, and pz uses the
light theme. Without `COLORFGBG`, pz uses the dark theme.

## Choosing a theme

```powershell
pz --use-theme light
pz --use-theme dark
```

Or in the settings file:

```json
{ "theme": "light" }
```

A name that resolves to no theme is an error. pz does not fall back to the
dark theme silently.

## A pair of themes

`--use-theme` also takes a pair, `light/dark`. The name before the slash is
used on a light terminal and the name after it on a dark one, so the theme
follows the terminal whichever way it is configured:

```powershell
pz --use-theme light/dark
```

## Where the theme files live

| Directory | Scope |
|---|---|
| `~/.pz/themes/*.json` | Yours, for every project. |
| `.pz/themes/*.json` | The project's, relative to the working directory. |

A project that is not trusted contributes no theme of its own.

Only the `.json` files in the directory are read. Extra files can be added for
one run:

```powershell
pz --theme "C:\path\to\theme.json"
pz --theme "C:\path\to\themes"
```

`--no-themes` turns the discovery and the loading off.

The `resources.themes` setting adds directories to the same list for every
run; see [Settings](settings.md).

## The format of a theme file

A theme file has to define **every** colour token pi requires. This one does:

```json
{
  "name": "midnight",
  "vars": {
    "bg": "#101018",
    "fg": "#d0d0d8"
  },
  "colors": {
    "accent": "#7aa2f7",
    "border": "#2a2a35",
    "borderAccent": "#7aa2f7",
    "borderMuted": "#2a2a35",
    "success": "#9ece6a",
    "error": "#f7768e",
    "warning": "#e0af68",
    "muted": "#565f89",
    "dim": "#565f89",
    "text": "fg",
    "thinkingText": "#565f89",
    "selectedBg": "#1f2335",
    "userMessageBg": "#1f2335",
    "userMessageText": "fg",
    "customMessageBg": "#1f2335",
    "customMessageText": "fg",
    "customMessageLabel": "#7aa2f7",
    "toolPendingBg": "#1f2335",
    "toolSuccessBg": "#1f2335",
    "toolErrorBg": "#1f2335",
    "toolTitle": "#7aa2f7",
    "toolOutput": "fg",
    "mdHeading": "#7aa2f7",
    "mdLink": "#7aa2f7",
    "mdLinkUrl": "#565f89",
    "mdCode": "#9ece6a",
    "mdCodeBlock": "#1f2335",
    "mdCodeBlockBorder": "#2a2a35",
    "mdQuote": "#565f89",
    "mdQuoteBorder": "#2a2a35",
    "mdHr": "#2a2a35",
    "mdListBullet": "#565f89",
    "toolDiffAdded": "#9ece6a",
    "toolDiffRemoved": "#f7768e",
    "toolDiffContext": "#565f89",
    "syntaxComment": "#565f89",
    "syntaxKeyword": "#7aa2f7",
    "syntaxFunction": "#7aa2f7",
    "syntaxVariable": "#e0af68",
    "syntaxString": "#9ece6a",
    "syntaxNumber": "#e0af68",
    "syntaxType": "#7aa2f7",
    "syntaxOperator": "#e0af68",
    "syntaxPunctuation": "#565f89",
    "thinkingOff": "#565f89",
    "thinkingMinimal": "#565f89",
    "thinkingLow": "#565f89",
    "thinkingMedium": "#7aa2f7",
    "thinkingHigh": "#7aa2f7",
    "thinkingXhigh": "#7aa2f7",
    "bashMode": "#e0af68"
  }
}
```

`colors` is required. `vars` is optional. `name` is optional; without it the
theme is registered under the file's name without the `.json` extension.

A colour is one of four things:

| Value | What it means |
|---|---|
| `"#rrggbb"` | The colour itself. |
| a number from 0 to 255 | The 256-colour index of the terminal. |
| `""` | The terminal's own default. |
| the name of a variable | The colour the `vars` block gives it. |

A colour may name a variable, and a variable may name another variable. A
variable that refers to itself is refused, and so is a variable the file does
not define.

```json
{ "colors": { "text": "fg" } }
```

The snippet is the `colors` block on its own; a theme file needs every token
listed below.

A colour that is none of these is an error. A theme file that does not parse
is an error: a theme directory is not a place for files that are quietly
ignored. A theme file is read with a 256 KiB limit.

## A theme file that leaves a colour out is refused

A theme file has to define every colour token pi requires. One that leaves
one of them out is refused, and the refusal names the tokens that are
missing:

```text
pz: the theme file is not usable: missing required colour tokens: border, text
```

A theme file is never patched with the colours of the dark theme. A typo in a
theme file would then be a silent default, and a silent default is what the
refusal exists to stop.

A colour token pi does not know is refused too, and the token is named:

```text
pz: the theme file is not usable: unknown colour token `accentt`
```

## A theme that changes on disk

The theme in use is watched. A theme file that changes on disk is read again
and the new colours are in the running session, without a restart. The file
is looked at four times a second.

A file that does not parse, or that is missing a colour token, leaves the
theme in use alone: the last good theme stays, and the reason of the refusal
is the sentence above.

A built-in theme is not a file, so there is nothing to watch.

## The colour keys

Every token in this section has to be in the file.

### The interface

`accent`, `border`, `borderAccent`, `borderMuted`, `success`, `error`,
`warning`, `muted`, `dim`, `text`, `thinkingText`.

### The backgrounds

`selectedBg`, `userMessageBg`, `userMessageText`, `customMessageBg`,
`customMessageText`, `customMessageLabel`, `toolPendingBg`, `toolSuccessBg`,
`toolErrorBg`.

### The tools

`toolTitle`, `toolOutput`, `toolDiffAdded`, `toolDiffRemoved`,
`toolDiffContext`.

### The markdown

`mdHeading`, `mdLink`, `mdLinkUrl`, `mdCode`, `mdCodeBlock`,
`mdCodeBlockBorder`, `mdQuote`, `mdQuoteBorder`, `mdHr`, `mdListBullet`.

### The thinking levels

`thinkingOff`, `thinkingMinimal`, `thinkingLow`, `thinkingMedium`,
`thinkingHigh`, `thinkingXhigh`.

### The syntax

`syntaxComment`, `syntaxKeyword`, `syntaxFunction`, `syntaxVariable`,
`syntaxString`, `syntaxNumber`, `syntaxType`, `syntaxOperator`,
`syntaxPunctuation`.

### The shell

`bashMode`.

## The colour keys pz fills in

These tokens are optional. A file that leaves one of them out gets the colour
pi falls back to:

| Token | The colour it falls back to |
|---|---|
| `scrollbarTrack` | `muted` |
| `scrollbarThumb` | `text` |
| `searchMatchBg` | `selectedBg` |
| `searchMatchText` | `text` |
| `thinkingMax` | `thinkingXhigh` |

## Which theme wins

The order is:

1. `--use-theme`, or the `theme` key of the settings file.
2. `PZ_THEME`.
3. `PI_THEME`.
4. The terminal's own appearance.

A theme loaded from a file wins over the built-in names: you asked for it by
name. When two files declare the same name, the one loaded last wins.

The `--use-theme` name is resolved after the theme directories are read, so a
theme you wrote is found by its own name.
