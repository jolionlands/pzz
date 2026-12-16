# Dictate a draft offline

1. Open the interactive composer and wait for the current turn to finish. Press **F9** at the insertion point. If your terminal reserves F9, enter `/voice` on an empty line.
2. Wait for **Listening** before speaking. The input meter shows microphone activity. Each recording ends after 30 seconds at most.
3. Press **F9** again or **Enter** to finish early. During transcription the microphone is off. Press **Esc** to discard the recording or cancel transcription.
4. Check the words in the editor. Dictation inserts one undoable edit. Send with a separate **Enter** only when the draft looks right.

This pack recognizes spoken English. Check filenames, code, names and punctuation carefully. It works best with short sentences. Use the keyboard for slash commands and shell commands.

## Install the pack

On Windows ARM64, extract the entire `pz-aarch64-windows-voice` CI artifact into its own directory and run `pz.exe`. For a separate pack, put the extracted files in a folder named `voice` beside the matching `pz` executable. Keep the helper, language files, license, notices and checksum list together.

```text
pz.exe
voice/
  pz-voice.exe
  miskal-en.lct2
  miskal-en-lm.tlm
  spm-en-1024-v1.model
  LICENSE
  THIRD_PARTY_NOTICES.txt
  SHA256SUMS
```

Linux and macOS use the same layout without the `.exe` suffix. The application looks only beside its executable. Keep the install directory under your control, since the helper is executable code. You can remove that folder to disable dictation. The rest of the application works without it.

## What stays local

- Each request starts a short-lived helper. The application does not keep a speech model or microphone stream running between requests.
- Audio stays in memory. The helper does not write recordings, contact a transcription service or fetch a model at runtime.
- Accepted text becomes an ordinary draft. If you submit it, your normal provider, history and session settings apply.
- A policy denial for `runtime/cmd/voice` disables both keyboard entry points. Print, RPC and startup commands cannot start the microphone.

## Troubleshooting

| Message or symptom | What to do |
| --- | --- |
| Voice pack missing | Check that the folder is next to the executable you actually launched. Avoid a second nested `voice` folder. |
| Cannot open the microphone | Select a default recording device and allow microphone access for desktop apps or your terminal. |
| No signal or no speech | Check mute and input level. Try a short sentence after the meter appears. |
| Transcribing | The time shown is a deadline. Older CPUs without AVX2 or NEON can take several minutes for a full clip. Press Esc to cancel. |
| Damaged model or incompatible helper | Replace the complete pack from the same build. The helper checks each model file before decoding. |

## Build from source

The regular Zig build has no audio dependency. To include speech, use Zig 0.17.0, Python 3.9 or later and a Rust toolchain with Cargo. CI uses Rust 1.100.1. Windows uses the MSVC toolchain for the helper. Linux needs ALSA development headers and `pkg-config` at build time and the ALSA library at runtime. On macOS install the Xcode command line tools. Build on the destination platform.

```sh
zig build voice -Doptimize=ReleaseSafe -Dgit-hash="$(git rev-parse --short=12 HEAD)"
```

The result is in `zig-out/bin`. The builder retrieves four files at an immutable [Miskal English revision](https://huggingface.co/freyavoice/miskal-en/tree/271217b2bbaed53051548071d0fa56e4de30f47c) and verifies both sizes and SHA-256 digests. The three model files total 7,751,628 bytes. The [Miskal engine](https://github.com/freyavoiceai/miskal/tree/53554ab040fe304254cc8c13bad2ccddbdc6f5d8) and the model are Apache-2.0 licensed. See `src/voice/vendor/miskal/ORIGIN.md` for loader changes.

For an offline build, prefetch the locked Cargo packages, set `CARGO_NET_OFFLINE=true` and set `PZ_VOICE_MODEL_DIR` to the directory containing the three pinned model files and their `LICENSE`. The builder rejects missing or modified inputs. This setting is used only at build time.

## Verify without a microphone

```sh
zig build test -Dgit-hash="$(git rev-parse --short=12 HEAD)" -Dtest-filter=VOICE- -Dtest-filter="voice pipe" --summary all
cargo test --locked --release --manifest-path src/voice/Cargo.toml -p pz-voice -p lct-engine
python3 -B src/voice/test_pack.py
espeak-ng -v en-us -s 155 -w example.wav 'Please open the file and run the tests.'
python3 -B src/voice/check_pack.py zig-out/bin/voice example.wav
```

The keyboard tests install a synthetic helper in an isolated directory. The separate speech check decodes the synthetic WAV five times and verifies rejection of a one-byte change to a copy of the tokenizer. These checks cover terminal behavior and decoding. They do not measure recognition quality on your microphone.
