# Local English speech with Chotu

The voice helper runs [Chotu v0.3](https://huggingface.co/KingNish/Chotu-TTS-v0.3/tree/1af3810a58e16ab40b0585a3601f8b1fe97d27fd) on the CPU. Synthesis returns 24 kHz mono samples. The helper reads the graph, voice, vocabulary and pronunciation dictionary from the same buffers the catalog verified. It runs offline and needs no Python interpreter.

## Installation layout

Install the optional [ONNX Runtime 1.27.0](https://github.com/microsoft/onnxruntime/releases/tag/v1.27.0) CPU pack for the helper's architecture. The `voice` and `voice-runtime` folders sit together under the directory containing `pz`.

| Platform | Runtime file |
| --- | --- |
| Windows | `voice-runtime/onnxruntime.dll` |
| Linux | `voice-runtime/libonnxruntime.so` |
| macOS | `voice-runtime/libonnxruntime.dylib` |

An explicit `PZ_VOICE_ORT` overrides the pack. Set it only to the absolute path of a trusted runtime library supporting ONNX Runtime C API 27. The library executes native code. The helper rejects a relative path and a redirected pack. The catalog cannot select a runtime library. The helper loads it only for Chotu.

## Catalog data

Use reviewed graph sources and pinned hashes. Before loading the runtime the helper checks the [ONNX protobuf](https://github.com/onnx/onnx/blob/v1.21.0/onnx/onnx.proto3) for external tensor references, including nested subgraphs and sparse values. It accepts self-contained graphs through ONNX IR 13. It rejects external tensor files, ORT FlatBuffers and unrecognized fields in tensor-bearing messages. ONNX Runtime still parses the graph before the helper can inspect input and output shapes. The helper registers no custom operator libraries.

| Role | Expected data |
| --- | --- |
| `model` | Chotu v0.3 streaming ONNX graph with 12 inputs and 10 outputs. Both INT8 MM and INT8 All have this signature. |
| `voice` | 224 little-endian float32 values, 896 bytes. Examples include `af_heart.bin` and `am_michael.bin`. |
| `vocab` | Chotu's `vocab.json` mapping phoneme characters to integer IDs. Zero marks prompt boundaries. |
| `lexicon` | [Misaki US gold](https://github.com/hexgrad/misaki/blob/fba1236595f2d2bf21d414ba6e57d25256afada3/misaki/data/us_gold.json), a UTF-8 JSON dictionary of pronunciations. |

The Chotu model card and [Misaki license](https://github.com/hexgrad/misaki/blob/fba1236595f2d2bf21d414ba6e57d25256afada3/LICENSE) specify Apache 2.0. [ONNX Runtime](https://github.com/microsoft/onnxruntime/blob/v1.27.0/LICENSE) uses the MIT license.

## Reading text

The Rust reader accepts plain UTF-8 and JSON Unicode escapes in dictionary keys and pronunciations. It uses the dictionary's default pronunciation for words with several readings. It handles common regular endings, reads whole numbers and decimal digits, and spells unfamiliar English identifiers. Names, abbreviations and words whose pronunciation depends on context can sound different from the intended reading. Use short English sentences for best results.

Input is limited to 1,024 UTF-8 bytes. Longer phoneme sequences split at a sentence or word boundary. Each segment starts with fresh state. The graph sees up to 16 phonemes per step and commits up to eight. The helper rejects invalid or silent output and reports an error if the speech would exceed 120 seconds.
