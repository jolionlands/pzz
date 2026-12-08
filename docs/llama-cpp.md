# llama.cpp

**pz has no `/llama` command.** This page is the deliberate N/A: it says what
pi has, and the pz-native way to reach a local model.

## What pi has

pi ships a llama.cpp integration. A `/llama` command downloads a GGUF model,
starts a local llama.cpp server on it, and points the session at that server.

## What pz has

There is no `/llama` command, no model downloader, and no bundled
llama.cpp. pz does not shell out to a model runner it did not start.

## The pz-native way: a custom provider

A local llama.cpp server speaks the OpenAI chat-completions dialect. Declare
it as a custom provider in `~/.pz/models.json`:

```json
{
  "local": {
    "baseUrl": "http://127.0.0.1:8080/v1",
    "api": "openai-completions",
    "apiKey": "not-needed",
    "models": [
      { "id": "my-model", "name": "My Model", "contextWindow": 32768 }
    ]
  }
}
```

Then run it:

```powershell
pz --provider local --model my-model
```

The `apiKey` is only there because the field is expected; a local server
that ignores the header does not care what it says. Use the `$VAR` form if
your server does want a token.

See [Custom providers](custom-provider.md) for the whole file format.

## A local server over a child process

`--provider-cmd <CMD>` is a different route. It replaces the HTTP provider
with a child process that speaks pz's own line protocol on stdin and stdout,
not the OpenAI dialect. It is the right tool when you write the model server
yourself; it is not the right tool for llama.cpp, which speaks HTTP.

```powershell
pz --provider-cmd "my-model-server --model foo"
```

The protocol is documented in
[Custom providers](custom-provider.md).

## What pz does not do for you

- It does not download a GGUF file for you.
- It does not start a llama.cpp server by itself.
- It does not manage a model cache.

Start the server yourself, then point pz at it. That keeps pz a single
binary with no model management in it, and it means the server's own flags
stay yours.

## The rule

A pz page never describes a command pz does not have. This page is the
record of that rule being applied.
