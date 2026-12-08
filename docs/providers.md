# Providers

pz ships three providers: `anthropic`, `openai` and `google`. You can add more
with a `models.json` file; see [Custom providers](custom-provider.md). A Pi
profile that loads Hub's extension sends every model through the hub; see
[Hub](hub.md).

| Provider | Wire protocol | OAuth | API key environment variable |
|---|---|---|---|
| `anthropic` | `anthropic-messages` | yes | `ANTHROPIC_API_KEY` |
| `openai` | `openai-responses` | yes | `OPENAI_API_KEY` |
| `google` | `google-generative-ai` | no | `GOOGLE_API_KEY` or `GEMINI_API_KEY` |

Anthropic also reads `ANTHROPIC_OAUTH_TOKEN`.

## Choosing a provider

```powershell
pz --provider anthropic --model claude-sonnet-4
pz --provider openai --model gpt-4o
```

In the TUI, `/provider` sets the provider and `/model` sets the model.

The default provider is `anthropic`.

## Authenticating

pz looks for a credential in this order:

1. The `--api-key <KEY>` flag.
2. The provider's environment variable.
3. The `~/.pz/auth.json` file.
4. An OAuth session, when the provider has one.

A provider with no credential anywhere fails at the first request, with the
name of the provider and nothing else in the message. pz does not print a key,
and it does not put one in a log, an error message or an audit record.

### OAuth

`/login` in the TUI starts the OAuth flow for `anthropic` or `openai`:

1. pz starts a loopback listener and prints the URL to open.
2. The browser completes the login.
3. pz exchanges the code and stores the token in `~/.pz/auth.json`.

The listener waits five minutes for the callback. A connection that does not
send a complete request within five seconds is a read timeout, and the server
waits for the next connection instead of giving up: a browser probe, a
request for the wrong path, a request with a missing parameter, or a
connection that stalls do not end the login. A genuine read error does.

The token is refreshed when it expires. An expired token is not refreshed in
offline mode; `--offline` refuses the refresh rather than failing later with
a confusing error.

Google has no OAuth flow in pz. Use an API key for it.

### API keys

```powershell
$env:ANTHROPIC_API_KEY = "sk-ant-..."
$env:OPENAI_API_KEY = "sk-..."
$env:GOOGLE_API_KEY = "..."
pz
```

The environment variable wins over the file, so a key in the environment is
the right choice for a one-off run and the file is the right choice for a
machine you control.

## The auth file

`~/.pz/auth.json` holds one entry per provider:

```json
{
  "anthropic": { "type": "oauth", "access": "...", "refresh": "...", "expires": 0 },
  "openai": { "type": "api_key", "key": "..." },
  "google": { "type": "api_key", "key": "..." }
}
```

The file is written atomically. On POSIX it is mode 0600.

Do not put a key in a project file, in a `models.json` that is committed, or in
a command-line flag on a shared machine: a flag is visible in the process
list.

## Checking a provider

```powershell
pz auth check --provider anthropic
pz auth check --provider openai --json
pz auth check --model anthropic/claude-sonnet-4
```

`check` reports whether the provider is ready without printing the
credential. The flags are:

| Flag | Meaning |
|---|---|
| `--json` | The report is JSON. |
| `--credentials` | The report carries the credential. Off by default. |
| `--no-refresh` | Do not refresh an expired OAuth token. |

The exit status is the answer: `0` ready, `1` not ready, `2` an invalid
provider state.

`--provider` and `--model` may not both be given.

## Printing a credential

```powershell
pz auth print-api-key --provider openai
pz auth print-bearer-token --provider anthropic
```

These write the credential to stdout, with one trailing newline, and nothing
else. They are meant for a shell that pipes the value somewhere. They take no
other flags.

Never run these in a shell that records its history, and never redirect their
output into a file that is committed.

## Provider-scoped environment values

An entry of `~/.pz/auth.json` may carry an `env` block. The values there are
the environment variables the provider's `$VAR` key references resolve
against, per provider, and they are used before the process environment.

```json
{
  "openai": {
    "type": "api_key",
    "key": "$ACME_TOKEN",
    "env": { "ACME_TOKEN": "..." }
  }
}
```

See [Custom providers](custom-provider.md) for the `$VAR` and `!command` key
forms.

## A local provider

To talk to a local server instead of a hosted API, declare it in
`~/.pz/models.json` as a custom provider with the `openai-completions`
protocol. See [Custom providers](custom-provider.md) and
[llama.cpp](llama-cpp.md).

`--provider-cmd <CMD>` is a different thing: it replaces the HTTP provider
with a child process that speaks pz's own line protocol.
