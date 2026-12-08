# Models

pz knows a small table of models out of the box and can learn more from
`~/.pz/models.json`.

## The built-in table

`pz --list-models` lists these fourteen ids:

| Provider | Model | Context window | Thinking |
|---|---|---|---|
| anthropic | `claude-opus-4` | 200 000 | yes |
| anthropic | `claude-sonnet-4` | 200 000 | yes |
| anthropic | `claude-haiku-3` | 200 000 | no |
| anthropic | `claude-3-5-sonnet` | 200 000 | no |
| anthropic | `claude-3-5-haiku` | 200 000 | no |
| openai | `gpt-4o` | 128 000 | no |
| openai | `gpt-4o-mini` | 128 000 | no |
| openai | `gpt-4-turbo` | 128 000 | no |
| openai | `o1` | 200 000 | yes |
| openai | `o1-mini` | 128 000 | yes |
| openai | `o1-pro` | 200 000 | yes |
| openai | `o3` | 200 000 | yes |
| openai | `o3-mini` | 200 000 | yes |
| openai | `o4-mini` | 200 000 | yes |

The context window is used to decide when a session has to be compacted. The
cost rates are used by the `/cost` command.

A versioned model id matches its base: `claude-opus-4-20250514` uses the
`claude-opus-4` entry. The longest matching prefix wins, so `gpt-4o-mini`
matches the mini entry and not `gpt-4o`.

A model that is not in the table still works: pz sends the id as given. It
just has no known context window, no cost rates and no thinking support flag,
so the defaults apply.

## The default model

The default model is `claude-opus-4-6` and the default provider is
`anthropic`. The settings file spells the default model `default`, which pz
resolves to `claude-opus-4-6`.

Ctrl+P and Alt+P cycle a different, shorter list, the scoped models:

- `claude-opus-4-6`
- `claude-sonnet-4-5`
- `claude-haiku-4-5-20251001`
- `gemini-2.5-pro`
- `gemini-2.5-flash`

Those are the ids pz sends for the Google models; the Google provider picks
the endpoint for them.


## Listing the models

```powershell
pz --list-models
pz --list-models claude
pz --list-models "*/claude-*"
```

The output is a two-column table, `PROVIDER` and `ID`. The optional argument
narrows the list. It accepts:

- a provider-qualified id, `anthropic/claude-sonnet-4`,
- a glob, `claude-*` or `claude-?onnet`, where the provider part may itself
  be a glob (`*/claude-*`),
- a bare substring, `sonnet`, which is matched against the id and then the
  provider.

## Naming a model

```powershell
pz --model claude-sonnet-4
pz --model anthropic/claude-sonnet-4
pz --model anthropic/claude-sonnet-4:high
```

The `provider/id` form is unambiguous. The bare id form is resolved against
the provider cycle. The `:level` suffix sets the thinking level for that run;
the levels are `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` and
`adaptive`.

## The cycle list

`--models` takes a comma-separated list of the models you want to cycle
through with Ctrl+P and Alt+P:

```powershell
pz --models claude-sonnet-4,claude-haiku-3
```

The same list can live in the settings file, as `enabledModels` (an array) or
`models` (one comma-separated string). `enabledModels` wins when both are
present.

The pattern grammar of `--models` is the same as the one `--list-models` takes:
an exact id, a provider-qualified id, a glob, or a bare substring.

## Thinking levels

| Level | Budget |
|---|---|
| `off` | No thinking. |
| `minimal` | 1 024 tokens |
| `low` | 4 096 tokens |
| `medium` | 10 240 tokens |
| `high` | 32 768 tokens |
| `xhigh` | 65 536 tokens |
| `max` | 131 072 tokens |
| `adaptive` | The provider picks the budget. |

`adaptive` is pz's own level. pi has no `adaptive`; there the closest is
`max`. `max` is also its own level in pz, with its own budget, not an alias of
`xhigh`.

In the TUI, Shift+Tab cycles the level and `/thinking` sets it directly.

## Custom models

`~/.pz/models.json` adds providers and models. See
[Custom providers](custom-provider.md) for the file format.

A custom model overrides the built-in entry of the same id. A custom provider
whose id matches a built-in one does not shadow it: the built-ins come first
in the registry, so they stay reachable.

## Cost

`/cost` shows what the session has cost so far, using the rates of the
built-in table or the `cost` block of a custom model.
