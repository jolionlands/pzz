# Voice controls

Enter `/voice` in the interactive composer to see the voices available on this device. Browsing is offline and leaves the microphone off. Move with **Up** and **Down**, press **Enter** to choose, or **Esc** to close. Wait for the current turn to finish first.

## Choose a model

The picker shows the name, total size and ID for each profile. **STT** turns speech into a draft. **TTS** reads text aloud. Choose each independently.

| Profile | What it does | Model bytes |
| --- | --- | ---: |
| `miskal-en` | Bundled English dictation with a language model, selected by default | 7,751,628 |
| `miskal-fast` | One decoding pass without the language model, reuses the bundled files | 5,870,142 |
| `system` | Default local speaker, using Windows Speech, macOS say or Linux eSpeak NG | 0 |
| `chotu-heart` | Downloadable English neural speaker | 4,249,252 |
| `chotu-michael` | Alternate speaker with the same network and dictionary | 4,249,252 |
| `chotu-small` | Smaller network with the Heart voice | 3,993,899 |

**Active** is your current choice. **Saved** means the files are already present. Choose **download** or **update** and confirm the model before any files are fetched. The helper reuses verified files shared between profiles. An update never changes the running selection until you accept it. **Try selected voice** reads a short sample.

### Change the dictation shortcut

Enter `/voice key` to open the chooser directly. It works before installing a speech pack. You can also press **K** in the voice picker or select **Dictation shortcut** in `/keys`.

Use **Up** and **Down** to select **Alt+M** (the default), **Alt+I**, **Alt+S**, **F5** through **F8**, or **Off**. Press **Enter** to save. Pressing a listed shortcut saves it directly. Press **R** to reset to Alt+M. Press **Esc** to go back. The selection takes effect immediately and is saved for future sessions in the same profile.

If the operating system reserves your preferred key, choose another. With **Off**, use **Dictate a draft** in `/voice` or enter `/voice record`. You can always finish with **Enter**. See [keybindings](keybindings.md#rebinding) for storage and conflicts.

### Dictate

1. Open the interactive composer and wait for the current turn to finish. Press your shortcut (normally **Alt+M**) at the insertion point, or enter `/voice record` on an empty line.
2. Wait for **Listening** before speaking. The input meter shows microphone activity. Each recording ends after 30 seconds at most.
3. Press your shortcut again or **Enter** to finish early. During transcription the microphone is off. Press **Esc** to discard the recording or cancel transcription.
4. Check the words in the editor. Dictation inserts one undoable edit. Send with a separate **Enter** only when the draft looks right.

This pack recognizes spoken English. Check filenames, code, names and punctuation carefully. It works best with short sentences. Use the keyboard for slash commands and shell commands.

### Read aloud

Choose **Speak last reply** or enter `/voice speak` to read the most recent assistant text. Use `/voice say Hello, world.` for a specific passage. Playback takes a single plain-text passage up to 1,024 UTF-8 bytes after whitespace folding. For a longer reply, pick a short excerpt. Press **Esc** to stop. Nothing is read aloud automatically.

## Use your own registry

Choose **Set registry URL or JSON file** and finish the command with a public HTTPS URL or an absolute path. Confirm only publishers you trust. Their catalog can link to other HTTPS hosts. SHA-256 protects against changed bytes and cannot establish whether a publisher's model is trustworthy or licensed for your use.

```text
/voice registry https://example.org/voices.json
/voice registry C:\voices\models.json
/voice refresh
/voice install english-demo
/voice use miskal-fast
/voice reset tts
/voice registry default
```

Replace the example source with your own. Use the schema and working example in `REGISTRY.md` (in the source tree, `src/voice/REGISTRY.md`). `src/voice/catalog.json` contains the built-in profiles. A version 1 catalog can add compatible Miskal STT or Chotu v0.3 TTS profiles without rebuilding pz. A new engine or model format still needs a helper update. Native libraries never come from the registry.

The selected profiles, catalog snapshot and content-addressed files live in `~/.pz/voice`. Set `PZ_VOICE_DIR` to an absolute local directory for a separate profile. Keep this directory private. `/voice refresh` checks the saved source. `/voice registry default` removes the custom catalog while keeping selected profiles. `/voice reset` restores both defaults without deleting downloads. Use `/voice reset stt` or `/voice reset tts` to reset one.

With `--offline`, remote registry and weight requests are disabled. You can still use saved voices, speak, dictate and import a local JSON catalog whose files are beside it. An HTTPS weight URL in a local catalog is also blocked unless its bytes are already available locally.

## Install the pack

On Windows ARM64, extract the whole `pz-aarch64-windows-voice-full` artifact into a directory under your control and run `pz.exe`. The smaller `pz-aarch64-windows-voice` artifact includes dictation and system speech. To add neural speech to it, extract the matching `voice-runtime-aarch64-windows` artifact into `voice-runtime` beside `voice`. Keep each folder's license, notices and checksum list with it.

```text
pz.exe
voice/
  pz-voice.exe
  miskal-en.lct2
  miskal-en-lm.tlm
  spm-en-1024-v1.model
voice-runtime/
  onnxruntime.dll
  onnxruntime_providers_shared.dll
```

Linux and macOS use the same layout without the `.exe` suffix. The optional library is `libonnxruntime.so` on Linux or `libonnxruntime.dylib` on macOS. For an existing compatible installation, set `PZ_VOICE_ORT` to the absolute path of a trusted ONNX Runtime 1.27 library. This loads native code. Keep the helper and library directories under your control.

## What stays local

- Speech and model operations start a short-lived helper. Changing a shortcut requires no helper. Ordinary typing keeps no speech model, microphone or speaker open.
- Recording, decoding and playback work offline. The helper keeps audio in memory. Only explicit imports, refreshes and installs can request model data. The picker allows 10 seconds to list models and up to 120 seconds for other operations. **Esc** stops it.
- Voice input, registry locations and playback requests travel through a local pipe. Transcribed text becomes a normal draft. Sending the draft uses your usual provider, history and session settings.
- Denying `runtime/cmd/voice` disables these controls. Print, RPC and startup commands cannot start the microphone.

## Troubleshooting

| Message or symptom | What to do |
| --- | --- |
| Voice pack missing | Check that the folder is next to the executable you actually launched. Avoid a second nested `voice` folder. |
| Cannot open the microphone | Select a default recording device and allow microphone access for desktop apps or your terminal. |
| Microphone disconnected or stopped responding | Reconnect or reselect the default recording device. To see the audio system's reason, open a terminal in the `voice` folder, run `pz-voice --dictate-v1`, wait for `READY`, then type `S` and press **Enter**. A failed capture prints `pz-voice: capture stopped:` and the reason. |
| No signal or no speech | Check mute and input level. Try a short sentence after the meter appears. |
| Transcribing | The time shown is a deadline. Older CPUs without AVX2 or NEON can take several minutes for a full clip. Press Esc to cancel. |
| Damaged model or incompatible helper | Replace the complete pack from the same build. The helper checks each model file before decoding. |
| No speech output | Check the default output device. For system playback on Linux install eSpeak NG. On Windows install an English speech voice. |
| Missing speech runtime | Install the full bundle or select the system voice with `/voice reset tts`. |
| Damaged downloaded files | Run `/voice install ID` to fetch and verify the model again. |
| Changed offer | Reopen `/voice` to confirm the current version, size and ID. |

## Build from source

The regular Zig build has no audio dependency. To include speech, use Zig 0.17.0, Python 3.9 or later and a Rust toolchain with Cargo. CI uses Rust 1.100.1. The TLS library needs a C compiler. Windows uses the MSVC toolchain for the helper. Linux needs ALSA development headers and `pkg-config` at build time and the ALSA library at runtime. On macOS install the Xcode command line tools. Build on the destination platform.

```sh
zig build voice -Doptimize=ReleaseSafe -Dgit-hash="$(git rev-parse --short=12 HEAD)"
```

The result is in `zig-out/bin`. The builder retrieves four files at an immutable [Miskal English revision](https://huggingface.co/freyavoice/miskal-en/tree/271217b2bbaed53051548071d0fa56e4de30f47c) and verifies both sizes and SHA-256 digests. The three model files total 7,751,628 bytes. The [Miskal engine](https://github.com/freyavoiceai/miskal/tree/53554ab040fe304254cc8c13bad2ccddbdc6f5d8) and the model are Apache-2.0 licensed. See `src/voice/vendor/miskal/ORIGIN.md` for loader changes.

For an offline build, prefetch the locked Cargo packages, set `CARGO_NET_OFFLINE=true` and set `PZ_VOICE_MODEL_DIR` to the directory containing the three pinned model files and their `LICENSE`. The builder rejects missing or modified inputs. This setting is used only at build time.

Use `zig build voice-full` with the same options for the [ONNX Runtime 1.27 CPU library](https://github.com/microsoft/onnxruntime/releases/tag/v1.27.0) on Windows ARM64 or x64, Linux x64 or macOS ARM64. This downloads a platform archive and verifies its pinned digest before reading the library and notices. For offline builds set `PZ_VOICE_ORT_ARCHIVE` to that archive. The [Chotu v0.3 voices](https://huggingface.co/KingNish/Chotu-TTS-v0.3) remain optional. Review the upstream model terms before using additional weights.

## Verify without a microphone

```sh
zig build test -Dgit-hash="$(git rev-parse --short=12 HEAD)" -Dtest-filter=VOICE- -Dtest-filter="voice pipe" --summary all
cargo test --locked --release --manifest-path src/voice/Cargo.toml -p pz-voice -p lct-engine
python3 -B src/voice/test_pack.py
espeak-ng -v en-us -s 155 -w example.wav 'Please open the file and run the tests.'
python3 -B src/voice/check_pack.py zig-out/bin/voice example.wav
```

The keyboard tests install a synthetic helper in an isolated directory. The separate speech check decodes the synthetic WAV five times and verifies rejection of a one-byte change to a copy of the tokenizer. These checks cover terminal behavior and decoding. They do not measure recognition quality on your microphone.

For the full pack, `python3 -B src/voice/check_models.py zig-out/bin/voice example.wav` downloads a neural profile into a temporary directory and renders a WAV without playing it. It also selects a new catalog ID offline and rejects a damaged voice file.
