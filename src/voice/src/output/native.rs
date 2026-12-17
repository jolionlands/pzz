//! Offline platform voices. Never place an utterance in argv or a file.
const TEXT: &str = "Invalid speech text";

pub fn system(text: &str) -> Result<(), String> {
    if text.len() > 1024 || text.trim().is_empty() || text.chars().any(char::is_control) {
        return Err(TEXT.into());
    }
    speak(text)
}

#[cfg(windows)]
fn speak(text: &str) -> Result<(), String> {
    use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx, CoUninitialize};

    // All SAPI objects are released before balancing this thread's COM initialization.
    unsafe {
        CoInitializeEx(None, COINIT_MULTITHREADED)
            .ok()
            .map_err(|_| "Unable to initialize speech")?;
        let result = sapi(text);
        CoUninitialize();
        result
    }
}

#[cfg(windows)]
fn sapi(text: &str) -> Result<(), String> {
    use windows::{
        Win32::{
            Media::Speech::{
                ISpObjectTokenCategory, ISpVoice, SPCAT_VOICES, SPF_IS_NOT_XML,
                SPTOKENKEY_ATTRIBUTES, SpObjectTokenCategory, SpVoice,
            },
            System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance, CoTaskMemFree},
        },
        core::{HSTRING, PCWSTR, w},
    };

    const VOICE: &str = "Install a Microsoft English speech voice";
    // SAFETY: SAPI runs synchronously in our initialized apartment. The HSTRING
    // lives through Speak, and SPF_IS_NOT_XML disables SAPI markup and audio tags.
    unsafe {
        let voices: ISpObjectTokenCategory =
            CoCreateInstance(&SpObjectTokenCategory, None, CLSCTX_INPROC_SERVER)
                .map_err(|_| VOICE)?;
        voices.SetId(SPCAT_VOICES, false).map_err(|_| VOICE)?;
        let tokens = voices
            .EnumTokens(w!("Vendor=Microsoft"), PCWSTR::null())
            .map_err(|_| VOICE)?;
        let mut count = 0;
        tokens.GetCount(&mut count).map_err(|_| VOICE)?;
        for i in 0..count {
            let token = tokens.Item(i).map_err(|_| VOICE)?;
            let attrs = token.OpenKey(SPTOKENKEY_ATTRIBUTES).map_err(|_| VOICE)?;
            let value = attrs.GetStringValue(w!("Language")).map_err(|_| VOICE)?;
            let language = value.to_string();
            CoTaskMemFree(Some(value.0.cast()));
            if english(&language.map_err(|_| VOICE)?) {
                let voice: ISpVoice =
                    CoCreateInstance(&SpVoice, None, CLSCTX_INPROC_SERVER).map_err(|_| VOICE)?;
                voice.SetVoice(&token).map_err(|_| VOICE)?;
                return voice
                    .Speak(&HSTRING::from(text), SPF_IS_NOT_XML.0 as u32, None)
                    .map_err(|_| super::DEVICE.into());
            }
        }
    }
    Err(VOICE.into())
}

#[cfg(any(windows, test))]
fn english(language: &str) -> bool {
    // SAPI stores semicolon-separated hexadecimal LANGIDs. The low ten
    // bits are the primary language, shared by all regional English voices.
    language
        .split(';')
        .any(|id| u16::from_str_radix(id.trim(), 16).is_ok_and(|lang| lang & 0x03ff == 9))
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn input(text: &str) -> Result<std::io::PipeReader, String> {
    use std::io::{Write, pipe};

    // At most 1025 bytes in the empty pipe, including the final newline.
    // Both say and espeak-ng can interpret double brackets as directives.
    let (reader, mut writer) = pipe().map_err(|_| "Unable to open speech input")?;
    writeln!(writer, "{}", text.replace(['[', ']'], " "))
        .map_err(|_| "Unable to write speech input")?;
    Ok(reader)
}

#[cfg(target_os = "macos")]
fn speak(text: &str) -> Result<(), String> {
    use std::{
        os::unix::process::CommandExt,
        process::{Command, Stdio},
    };

    // Preserve the helper PID so the parent's cancellation stops say itself.
    let error = Command::new("/usr/bin/say")
        .stdin(input(text)?)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .exec();
    Err(format!("Unable to start system speech ({})", error.kind()))
}

#[cfg(target_os = "linux")]
fn speak(text: &str) -> Result<(), String> {
    use std::{
        io::Read,
        process::{Command, Stdio},
    };

    const LIMIT: usize = super::SECONDS * super::MAX_RATE * 2 + 4096;
    const FAILED: &str = "eSpeak NG could not generate speech";
    // Only the helper owns an audio stream. Cancelling it also closes the
    // synthesizer's output pipe, so no child can continue speaking.
    let mut child = Command::new("/usr/bin/espeak-ng")
        .args(["-b", "1", "-v", "en", "--stdin", "--stdout"])
        .stdin(input(text)?)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "Install espeak-ng for system speech")?;
    let mut wav = Vec::new();
    let result = child
        .stdout
        .take()
        .ok_or(FAILED)?
        .take(LIMIT as u64 + 1)
        .read_to_end(&mut wav);
    if result.is_err() || wav.len() > LIMIT {
        let _ = child.kill();
    }
    let status = child.wait().map_err(|_| FAILED)?;
    if !status.success() || result.is_err() || wav.len() > LIMIT {
        return Err(FAILED.into());
    }
    let (samples, rate) = decode(&wav)?;
    super::play(&samples, rate)
}

#[cfg(target_os = "linux")]
fn decode(mut data: &[u8]) -> Result<(Vec<f32>, u32), String> {
    use super::AUDIO;
    // eSpeak's nonseekable WAV stream advertises a placeholder data length.
    // Parse the header with hound, then bound PCM by the actual bytes received.
    let spec = hound::WavReader::new(&mut data).map_err(|_| AUDIO)?.spec();
    let rate = spec.sample_rate as usize;
    let (frames, tail) = data.as_chunks::<2>();
    if spec.sample_format != hound::SampleFormat::Int
        || spec.channels != 1
        || spec.bits_per_sample != 16
        || !(8000..=super::MAX_RATE).contains(&rate)
        || frames.is_empty()
        || !tail.is_empty()
        || frames.len() > rate * super::SECONDS
    {
        return Err(AUDIO.into());
    }
    let samples = frames
        .iter()
        .map(|&b| i16::from_le_bytes(b) as f32 / 32768.)
        .collect();
    Ok((samples, spec.sample_rate))
}

#[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
fn speak(_: &str) -> Result<(), String> {
    Err("System speech is unavailable on this platform".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_control_sequences_and_oversize_text_before_synthesis() {
        for text in ["   ", "bad\0input", "\x01s", "\x1b[0m", &"é".repeat(513)] {
            assert_eq!(system(text), Err(TEXT.into()));
        }
    }

    #[test]
    fn recognizes_regional_english_sapi_tokens() {
        assert!(english("409"));
        assert!(english("40c; 0809"));
        assert!(english("C09"));
        assert!(!english("40c;411"));
        assert!(!english("409xyz"));
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn input_is_plain_text_even_for_options_and_speech_directives() {
        use std::io::Read;
        let mut text = String::new();
        input("-o file [[volm 0]] café")
            .unwrap()
            .read_to_string(&mut text)
            .unwrap();
        assert_eq!(text, "-o file   volm 0   café\n");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn streaming_wav_uses_actual_frames_and_rejects_partial_pcm() {
        let mut wav = b"RIFF\x24\xf0\xff\x7fWAVEfmt \x10\0\0\0\x01\0\x01\0\x22\x56\0\0\x44\xac\0\0\x02\0\x10\0data\0\xf0\xff\x7f".to_vec();
        assert!(decode(&wav).is_err());
        wav.extend([0, 128, 0, 64]);
        assert_eq!(decode(&wav), Ok((vec![-1., 0.5], 22_050)));
        wav.push(42);
        assert!(decode(&wav).is_err());
        wav.resize(44 + 22_050 * 2 * super::super::SECONDS + 2, 0);
        assert!(decode(&wav).is_err());
    }
}
