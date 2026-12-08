# Custom providers

`~/.pz/models.json` is the registry of providers and models. It is the way to
point pz at an endpoint it does not ship: a gateway, a proxy, a local server,
a fine-tuned model.

The file is optional. When it is absent, the built-in providers are the whole
registry. When it is present and does not parse, pz refuses to start: a broken
registry must not quietly resolve your models to nothing.

## The shape of the file

The root is an object whose keys are provider ids:

```json
{
  "acme": {
    "baseUrl": "https://api.acme.test/v1",
    "api": "openai-completions",
    "apiKey": "$ACME_API_KEY",
    "models": [
      {
        "id": "acme-large",
        "name": "Acme Large",
        "reasoning": false,
        "input": ["text"],
        "contextWindow": 128000,
        "maxTokens": 8192,
        "cost": { "input": 3.0, "output": 15.0 }
      }
    ]
  }
}
```

A `{"providers": { ... }}` wrapper is accepted too. A root key that carries a
provider's own field (`baseUrl`, `api`, `apiKey`, `headers`, `authHeader`,
`compat`, `models`, `modelOverrides`, `oauth`, `name`) is read as that field
and not as a provider id, so a provider may be called `providers`.

## Provider fields

| Field | Meaning |
|---|---|
| `baseUrl` | The endpoint. Required unless the entry is declaration-only (see below). |
| `api` | The wire protocol. Optional when the provider is one pz ships: the built-in dialect is inherited. |
| `apiKey` | The credential spec. See the key forms below. |
| `headers` | Extra request headers, an object of string values. |
| `authHeader` | Present the key as `Authorization: Bearer` instead of the dialect's own header. |
| `compat` | Protocol tuning, an object. |
| `models` | The models of this provider. |
| `modelOverrides` | Per-model patches for a provider pz does not host. |
| `oauth` | The OAuth flow. Only `radius` exists. |

### `api`

| Value | Protocol |
|---|---|
| `openai-completions` | The OpenAI chat-completions dialect. |
| `openai-responses` | The OpenAI responses dialect. |
| `anthropic-messages` | The Anthropic messages dialect. |
| `google-generative-ai` | The Google generative-AI dialect. |
| `openai-codex-responses` | The OpenAI Codex responses dialect. |
| `azure-openai-responses` | The Azure OpenAI responses dialect. |
| `mistral-conversations` | The Mistral conversations dialect. |
| `bedrock-converse-stream` | The Bedrock converse-stream dialect. |
| `pi-messages` | The pi-messages dialect. |
| `openai-decisions` | The OpenAI decisions dialect. |
| `llama-cpp-classify` | The llama.cpp classify dialect. |
| `typesafe-system-one` | The TypeSafe system-one dialect. |
| `cloudflare-workers-ai-system-one` | The Cloudflare Workers AI system-one dialect. |

A dialect pz does not know does not take the file down: the provider loads and
is refused when it is used, with a message that names the dialect.

A dialect pz knows but cannot write yet is refused the same way. In
Pi-profile mode the gate opens one dialect at a time, as each Pi-shaped
writer lands: `models_json.dialects` names the writer of every open dialect,
and `Api.hasPiWriter` is the gate. The refusal names the dialect and says it
is not yet supported in Pi-profile mode.

### Azure OpenAI

A Pi-profile run over `azure-openai-responses` speaks pi's azure provider. The
`api` selects the writer, so the entry is an ordinary custom provider:

```json
{
  "providers": {
    "azure": {
      "baseUrl": "https://my-res.openai.azure.com/openai/v1",
      "api": "azure-openai-responses",
      "models": [{ "id": "gpt-5.2", "name": "GPT-5.2", "reasoning": true }]
    }
  }
}
```

pi's `AZURE_OPENAI_*` values are read where pi reads them, and take precedence
over the file's `baseUrl`:

| Variable | Meaning |
|---|---|
| `AZURE_OPENAI_API_KEY` | The credential, when the entry names no `apiKey`. |
| `AZURE_OPENAI_BASE_URL` | The endpoint. |
| `AZURE_OPENAI_RESOURCE_NAME` | Builds `https://<name>.openai.azure.com/openai/v1`. |
| `AZURE_OPENAI_API_VERSION` | Must be `v1` (the default): pz writes the v1 surface. |
| `AZURE_OPENAI_DEPLOYMENT_NAME_MAP` | `"<modelId>=<deployment>,..."`: the wire model. |

The request `model` is the deployment name, not the model id, and the api
version is the v1 surface the base URL already carries: a dated api version is
refused rather than sent to the wrong path. A native (non-Pi) run has no azure
client, so the dialect is refused outside Pi-profile mode.

### `apiKey`

Three forms:

| Form | Meaning |
|---|---|
| `"sk-..."` | A literal key. |
| `"$ACME_KEY"` or `"${ACME_KEY}"` | An environment variable. |
| `"!op read op://acme/key"` | A command whose output is the key. |

The `!command` form is split into argv and run by pz with a scrubbed
environment. It is not run through a shell, so a value from a file is not
re-interpreted. A `!` with nothing after it is an error.

An unset environment reference is an error too, not a silent empty key.

A provider may carry its own `env` block in `~/.pz/auth.json`; those values
are used before the process environment when a `$VAR` reference is resolved.

### `compat`

The `compat` object carries protocol-level switches. The keys pz reads are
documented with the wire formats they affect; unknown keys are kept and
ignored.

### `oauth`

Only `radius` is implemented. A provider that names an OAuth flow must also
name a `baseUrl`, because the flow talks to the provider and not to one of
its models. pz refuses a flow it cannot run.

## Model fields

| Field | Meaning |
|---|---|
| `id` | The model id that is sent. Required. |
| `name` | The display name. Defaults to the id. |
| `reasoning` | Whether the model does extended thinking. |
| `input` | The modalities the model takes, for example `["text", "image"]`. |
| `contextWindow` | The context window in tokens. |
| `maxTokens` | The output limit. |
| `cost` | The pricing. |
| `api` | A dialect that differs from the provider's. |
| `baseUrl` | An endpoint that differs from the provider's. |
| `headers` | Extra headers for this model only. |
| `samplingParams` | The sampling defaults every request starts from. |
| `thinkingLevelMap` | The wire value each thinking level takes for this model. |

### `cost`

Dollars per million tokens:

```json
"cost": {
  "input": 3.0,
  "output": 15.0,
  "cacheRead": 0.3,
  "cacheWrite": 3.75,
  "tiers": [
    { "inputTokensAbove": 200000, "input": 6.0, "output": 22.5 }
  ]
}
```

A tier applies once a request's input tokens are above `inputTokensAbove`.

### `thinkingLevelMap`

```json
"thinkingLevelMap": { "off": null, "low": "low", "high": "high" }
```

A level that is absent keeps pz's own spelling. A level mapped to `null` is
not supported by that model, and pz leaves it out of the request.

## Declaration-only entries

An entry with no `baseUrl` patches models of a provider pz does not host. It
owns no endpoint, so it can never be called: pz refuses it when it is used
instead of guessing a host.

```json
{
  "acme": {
    "modelOverrides": [
      { "id": "acme-large", "contextWindow": 200000, "reasoning": true }
    ]
  }
}
```

## Using a custom provider

```powershell
pz --provider acme --model acme-large
pz --provider acme --model acme/acme-large
pz --list-models acme
```

A custom provider whose id matches a built-in one does not shadow it: the
built-ins come first in the registry, so they stay reachable. A custom model
with the same id as a built-in one does override it.

## A local server

A local server that speaks the OpenAI chat-completions dialect is a custom
provider with a `baseUrl` that points at `http://127.0.0.1:PORT`:

```json
{
  "local": {
    "baseUrl": "http://127.0.0.1:8080/v1",
    "api": "openai-completions",
    "apiKey": "not-needed",
    "models": [{ "id": "my-model", "name": "My Model" }]
  }
}
```

See also [llama.cpp](llama-cpp.md).

## The child-process transport

`--provider-cmd <CMD>` is a different thing. It replaces the HTTP provider
with a child process that pz talks to over a pipe, using pz's own line
protocol. When it is given, the `models.json` registry is not consulted at
all.

```powershell
pz --provider-cmd "my-model-server --model foo"
```

On Windows pz resolves the shell behind that command itself: `bash.exe` on
`PATH`, then the Git for Windows default locations, then
`powershell.exe`. The command string is handed to the shell verbatim. Under
the PowerShell fallback, POSIX-isms in the command fail, so a provider script
should be PowerShell-compatible when no bash exists.

### What pz sends

One JSON object on the child's standard input:

```json
{"model":"my-model","provider":"anthropic","msgs":[{"role":"user","parts":[{"type":"text","text":"hello"}]}],"tools":[{"name":"read","desc":"Read file","schema":"{}"}],"opts":{"temp":0.25,"top_p":0.9,"max_out":128,"stop":[]}}
```

### What the child sends

One line per event on the child's standard output. The verb, a colon, then the
value:

| Line | Meaning |
|---|---|
| `text:<text>` | An answer fragment. |
| `thinking:<text>` | A thinking fragment. |
| `tool_call:<id>\|<name>\|<args>` | A tool call. |
| `tool_result:<id>\|<0 or 1>\|<output>` | A tool result. |
| `usage:<in>,<out>,<total>` | The token counts. |
| `stop:<reason>` | The end of the turn. The reason is `done`, `max_out`, `tool`, `canceled` or `err`. |
| `err:<message>` | An error. |

A `stop` line is required: a stream that ends without one is an error. An
unknown verb is an error.

## Secrets

A key in `models.json` is a key in a plain file. Prefer the `$VAR` form, or
the `!command` form, so the secret lives in one place and not in two.
