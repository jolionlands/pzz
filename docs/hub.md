# Hub

A Pi profile that loads Hub's `provider-hub.ts` extension gets a
`hub` provider. pz provides the same provider natively: every model request
goes to the hub, which forwards it to the upstream provider and records
it. `/model` and `--list-models` show the hub's catalog, the same list Pi shows.

## Connecting

pz reads the variables the extension reads:

| Variable | Meaning |
|---|---|
| `HUB_BASE_URL` | The hub endpoint. Default `http://127.0.0.1:8280/v1`. |
| `HUB_MCP_URL` | The hub's MCP endpoint. Default: the base URL with `/v1` replaced by `/mcp`. |
| `HUB_IDENTITY` | The identity pz reports to the hub. |
| `HUB_MCP_TOKEN` | The hub token. |
| `HUB_MCP_TOKEN_FILE` | A file holding the hub token, used when `HUB_MCP_TOKEN` is unset. A relative path is resolved against the Hub home. |
| `HUB_HOME` | The Hub checkout whose `config/` pz reads. Default: the checkout the extension was loaded from. |
| `HUB_REQUEST_TIMEOUT_MS` | The request timeout. |

An endpoint other than the default loopback needs an explicit token. Without
one pz does not start the provider and names the missing variable. No error
pz prints contains the token or the URL.

## The default model

The profile's `settings.json` names it, as it does for Pi:

```json
{
  "defaultProvider": "hub",
  "defaultModel": "deepseek/deepseek-v4.1-flash",
  "defaultThinkingLevel": "max"
}
```

The model id is the hub's id as `--list-models hub` prints it, slashes
included. For one run, name another one:

```powershell
pz --model hub/MiniMax-M3.1-Flash
```

In the TUI, `/model` picks from the same list. A thinking level the model does
not support is clamped the way Pi clamps it.

pz's own `~/.pz/settings.json` is layered over the profile, and Pi never reads
it. When that file names `"provider": "hub"`, its `model` wins over the
profile's `defaultModel`, so pz and Pi start on different models. Leave
`provider` and `model` out of it to let the profile decide.

pz does not switch to another provider when the hub refuses a request (a plan
window spent, an upstream down). It retries the same model as Pi does, then
shows the hub's error. Any fallback between upstreams is the hub's.

## Adding a provider later

The catalog is `<home>/config/providers.json` and the token limits are
`<home>/config/model_limits.json`, in the Hub checkout. Pi and pz read both
files at start. Add the provider to Hub; once that checkout's
`config/providers.json` lists it, the next pz start shows its models in
`/model`, and its requests go through the hub like every other one. pz itself
needs no change.

The hub can serve a model before the checkout's files list it. pz also reads
the hub's live catalog (`/api/router/providers`, at most 4 seconds, with the
hub's token and to the hub only; a redirect is refused) and keeps a copy in
`~/.pz/hub-catalog.json`:

- At start pz reads that copy with the files, without waiting for the
  network; an interactive start on a Hub model then refreshes it in the
  background (a run on another provider never asks the hub for it).
- A provider the live catalog (fresh or copied) lists takes its models from
  it: its live list replaces the file's list for that provider, whole. The
  files still supply the providers the live catalog does not list.
- Limits come from `model_limits.json` records first. The hub publishes only
  a context window for each model (`context_length`), no output limits: a
  live model without a record gets that context window and the record file's
  fallback output (`max_output_tokens`, `default_output_tokens`). pz would
  read output limits the hub published, but it publishes none today.
- When the model a run calls is in neither the files nor the copy, pz asks the
  hub once before the run starts. If the hub lists it, the run uses it and the
  copy is updated. If it does not, pz says so and names the model; it never
  switches to `hub-auto` instead.
- `/hub-refresh` fetches the live catalog now and reports how many models it
  lists (`Hub: refreshed N models`); `/model` shows them at once. A refresh
  (this command or the background one) never changes the run's model: when the
  hub no longer lists it, pz names it in one line (`Hub no longer lists
  hub01/qwen4-35b-a3b · /model to pick another`) and the next turn on it fails
  with the line a start would show.

`--file-catalog` turns all of that off for one run: the catalog is the
checkout's files alone, the one Pi's extension reads. pz does not read or
write `~/.pz/hub-catalog.json`, never asks the hub for the live catalog,
and runs no background refresh (`/hub-refresh` says so). `pz
--file-catalog --list-models` therefore lists what `pi --list-models` lists
from the same profile, which is what the installer's models probe compares
(`tools/drift/pz_pi_diff.py`); the probe lists pz a second time without the
flag and reports the lanes only the live catalog adds, as information.

An explicit-only provider's models go to the hub as `<provider>/<model>`
(`hub01/qwen4-35b-a3b`). A live id is the provider's own id as the hub's
config writes it, so it always takes the prefix. One exception, for stale Pi catalog copies only (the
laptop's copy of `hub01` writes `hub01/qwen3.8-27b-nvfp4`): for a provider the
live catalog does not list, a file id that already starts with
`<provider>/` is sent as written, not prefixed again.

To change how one Hub model is described to pz (its context window, whether
it reasons), use `modelOverrides` for `hub` in the profile's `models.json`.
They apply on top of the catalog. See [Custom providers](custom-provider.md).

## A provider outside Hub

A `models.json` custom provider talks to its endpoint directly. Its key can be
a literal, an environment variable (`"$ACME_KEY"`) or a command
(`"!op read op://acme/key"`); see [Custom providers](custom-provider.md).
Requests to it bypass the hub, so the hub records nothing for them.
