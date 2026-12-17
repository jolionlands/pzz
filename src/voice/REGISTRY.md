# Voice models

Use `/voice list` to see speech recognition (STT) and speech synthesis
(TTS) models. The two selections are independent. Start with the bundled
English recognizer and your operating system's default voice, or install a
neural voice explicitly.

```text
/voice install chotu-heart
/voice use miskal-fast
/voice list
/voice reset tts
```

The same verbs work from a shell, for example `pz-voice --models list`.
Quote file paths with spaces in your shell.

| Command | Effect |
| --- | --- |
| `list` | Show cached offers, selected models and total bytes per model, including shared files. |
| `install ID` | Fetch missing or damaged files, verify them and select this model. Repeat to repair a model. |
| `use ID` | Verify an installed or bundled model and select it offline. |
| `registry SOURCE` | Import a catalog from an absolute local path or an HTTPS URL. Only the catalog is read. |
| `refresh` | Read the last imported source again. |
| `registry default` | Stop using the extra catalog. Keep current selections. |
| `reset [stt\|tts]` | Restore one or both default selections. Keep cached files and the catalog. |

A catalog change never selects a new model. A selected entry removed by
the publisher remains listed while selected. An `update` row means a new
revision is available for the selected ID. Use `install ID` to switch to
it. A failed import preserves the previous catalog. A failed download
preserves the selection. Previously verified files can be reused next time.

## Add a compatible model

Save the following as `/opt/voices/models.json`, then run
`/voice registry /opt/voices/models.json` and `/voice install english-demo`.
On Windows use an absolute drive path such as `C:\voices\models.json`.
This example shares the two files already shipped for Miskal Fast.

```json
{
  "version": 1,
  "models": [
    {
      "id": "english-demo",
      "kind": "stt",
      "name": "English demo",
      "engine": "miskal-en",
      "assets": [
        {
          "role": "acoustic",
          "bytes": 5854208,
          "sha256": "4e33219daf775b16fc2ea7decd5d8c689e833d67d9ad525382e9876e75b1030e",
          "url": "https://huggingface.co/freyavoice/miskal-en/resolve/271217b2bbaed53051548071d0fa56e4de30f47c/miskal-en.lct2"
        },
        {
          "role": "tokens",
          "bytes": 15934,
          "sha256": "277660be595c3c99abecbcc7b5375507920cf76a6a6d7f765389cd3331f74d4f",
          "url": "https://huggingface.co/freyavoice/miskal-en/resolve/271217b2bbaed53051548071d0fa56e4de30f47c/spm-en-1024-v1.model"
        }
      ]
    }
  ]
}
```

To offer another model, give it a unique ID and provide the exact byte
count and lowercase SHA-256 of each file. Match the engine's file formats,
tensor shapes and tokens. Additional compatible models can be published
in the catalog without rebuilding the helper. A new engine requires code.

| Kind | Engine | Required asset roles |
| --- | --- | --- |
| `stt` | `miskal-en` | `acoustic` (LCT2), `tokens` (SentencePiece), optional `lm` (TLM) |
| `tts` | `chotu-v03` | `model` (Chotu v0.3 ONNX), `voice` (voice vector), `vocab` and `lexicon` (JSON) |

Use the exact fields shown. Each role appears once. The `system` engine
is built in. Catalogs cannot supply commands, plugins or alternative
system voices.

* Use 1–40 lowercase ASCII letters, digits or hyphens for the ID. Built-in
  IDs are reserved. Names can contain letters, numbers, ASCII punctuation
  and spaces up to 80 UTF-8 bytes.
* Use public HTTPS URLs without credentials, query strings or fragments.
  For an offline local catalog, a plain sibling filename such as
  `english.bin` also works. Start with a letter or digit and use only
  ASCII letters, digits, dots, underscores and hyphens. Links, subfolders,
  device names and parent traversal are rejected.
* A v1 catalog holds 1–56 additional models in up to 256 KiB of UTF-8 JSON.
  The list reserves two of 64 rows for saved selections no longer offered.
  Every file must be nonempty and the total per model is at most 128 MiB.

## Storage and trust

Set `PZ_VOICE_DIR` to an absolute local directory to isolate the registry,
or use the default `~/.pz/voice`. Keep it private. The directory contains
`registry.json`, pinned selections in `stt.json` and `tts.json`, and files
named by their SHA-256. The registry source is saved for manual refresh.
No project file is consulted automatically.

Only import catalogs from publishers you trust. A hash verifies the
publisher's chosen bytes. It cannot guarantee that the model is safe,
compatible or licensed for your use. A remote catalog can direct an
explicit install to other HTTPS hosts. Downloads use the helper's built-in
TLS client with WebPKI roots and environment proxy settings, including
`NO_PROXY`. Only HTTPS redirects are permitted, up to five per request.
DNS resolution and connection setup each have a 10-second timeout. Each
transfer is limited to 180 seconds, including redirects and the response
body. Stopping the helper closes its open connections.

One process at a time can change a voice directory. If another change is
running, wait for it to finish and retry. The empty `.writer` file can
remain in the directory. The operating system releases the lock when
the process exits. Listing and loading continue to work during an install.

Listing checks file presence and length. Selecting, installing and loading
verify SHA-256 over the exact bytes handed to the engine. Recording and
speech playback never fetch files. If a file has changed, reinstall it
from the trusted source.

## Helper output

`pz-voice --models list` returns one tab-separated line per offer. The
fields are kind, ID, state, byte count, name, engine and a 64-character
SHA-256 fingerprint. The fingerprint covers the offer and its source.
A picker can pass it after the ID in `install ID FINGERPRINT` or
`use ID FINGERPRINT`. If the offer changed since the list was shown,
the helper rejects the request before downloading or selecting anything.
Omitting the fingerprint uses the current offer.

## Built-in sources

[The embedded catalog](catalog.json) pins the following Apache-2.0 sources.

* [Freya Voice AI Miskal English](https://huggingface.co/freyavoice/miskal-en/tree/271217b2bbaed53051548071d0fa56e4de30f47c)
  supplies the acoustic model and tokenizer for `miskal-en` and
  `miskal-fast`. Only `miskal-en` uses the language model.
* [KingNish Chotu TTS v0.3](https://huggingface.co/KingNish/Chotu-TTS-v0.3/tree/1af3810a58e16ab40b0585a3601f8b1fe97d27fd)
  supplies the ONNX models, voice vectors and vocabulary. `chotu-heart`
  and `chotu-michael` share the INT8 MM model. `chotu-small` uses the INT8
  All model and the Heart voice.
* [Hexgrad Misaki](https://github.com/hexgrad/misaki/blob/fba1236595f2d2bf21d414ba6e57d25256afada3/misaki/data/us_gold.json)
  supplies the shared US English lexicon for the three Chotu voices.

The `system` entry has no model files. Its voice and availability depend
on the operating system.
