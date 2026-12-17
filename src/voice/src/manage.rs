//! A single local, non-recording operation. The UI sends sensitive input through
//! the same private pipe pair used for dictation, never as a process argument.
use crate::{chotu, output, registry};
use std::ffi::OsString;
use std::io::{self, BufRead, Cursor, Read, Write};

const MAX_REQUEST: usize = 3072;
const MAX_SPEECH: usize = 1024;
const BAD: &str = "Invalid voice request";
type Result<T> = std::result::Result<T, String>;

fn plain(c: char) -> bool {
    !(c.is_control()
        || matches!(c, '\u{061c}' | '\u{200e}'..='\u{200f}' |
        '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{206f}' | '\u{feff}'))
}

fn prompt(raw: &str) -> Result<&str> {
    let text = raw.trim();
    if text.is_empty() || text.len() > MAX_SPEECH || !text.chars().all(plain) {
        return Err("Use a short plain-text passage up to 1024 bytes".into());
    }
    Ok(text)
}

fn speak(raw: &str, render: bool) -> Result<String> {
    let text = prompt(raw)?;
    let selected = registry::selected("tts")?;
    match selected.engine.as_str() {
        "system" if !render => output::system(text)?,
        "system" => return Err("Choose a Chotu voice to render a WAV file".into()),
        "chotu-v03" => {
            let pcm = chotu::synthesize(&selected.assets, text)?;
            if render {
                let wav = wave(&pcm)?;
                io::stdout()
                    .lock()
                    .write_all(&wav)
                    .map_err(|_| "Cannot write audio")?;
            } else {
                output::play(&pcm, 24_000)?;
            }
        }
        _ => return Err("Unsupported speech engine".into()),
    }
    Ok(format!("Spoken with {}", selected.id))
}

fn wave(samples: &[f32]) -> Result<Vec<u8>> {
    let spec = hound::WavSpec {
        channels: 1,
        sample_rate: 24_000,
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };
    if samples.is_empty() || samples.len() > 120 * 24_000 {
        return Err("Invalid speech duration".into());
    }
    let mut bytes = Cursor::new(Vec::new());
    let mut writer = hound::WavWriter::new(&mut bytes, spec).map_err(|_| BAD)?;
    for &v in samples {
        if !v.is_finite() {
            return Err("Invalid synthesized audio".into());
        }
        writer
            .write_sample((v.clamp(-1.0, 1.0) * 32767.0).round() as i16)
            .map_err(|_| BAD)?;
    }
    writer.finalize().map_err(|_| BAD)?;
    Ok(bytes.into_inner())
}

fn parse(input: &str) -> Result<Vec<String>> {
    if input.len() > MAX_REQUEST || input.is_empty() || !input.chars().all(plain) {
        return Err(BAD.into());
    }
    let (op, arg) = input.split_once(' ').unwrap_or((input, ""));
    match (op, arg) {
        ("list" | "refresh" | "reset", "") => Ok(vec![op.to_owned()]),
        ("install" | "use", value) if value.contains(' ') => {
            let (id, pin) = value.split_once(' ').ok_or(BAD)?;
            if id.is_empty() || pin.len() != 64 || !pin.bytes().all(|v| v.is_ascii_hexdigit()) {
                return Err(BAD.into());
            }
            Ok(vec![op.to_owned(), id.to_owned(), pin.to_owned()])
        }
        ("registry" | "install" | "use" | "say" | "reset", value) if !value.trim().is_empty() => {
            Ok(vec![op.to_owned(), value.trim().to_owned()])
        }
        _ => Err(BAD.into()),
    }
}

fn request(input: impl Read) -> Result<String> {
    let mut line = String::new();
    io::BufReader::new(input.take((MAX_REQUEST + 1) as u64))
        .read_line(&mut line)
        .map_err(|_| BAD)?;
    let input = line.strip_suffix('\n').ok_or(BAD)?;
    if let Some(rest) = input.strip_prefix("offline ") {
        let args = parse(rest)?;
        return registry::local(&args);
    }
    let args = parse(input)?;
    match args.as_slice() {
        [cmd, text] if cmd == "say" => speak(text, false),
        [cmd] if cmd == "list" => registry::picker(),
        _ => registry::command(&args),
    }
}

fn response(value: Result<String>) -> String {
    match value {
        Ok(body)
            if body.len() <= 16000 && body.chars().all(|c| plain(c) || c == '\t' || c == '\n') =>
        {
            format!("OK\t{}\n", body.trim_end_matches('\n'))
        }
        Err(reason) if !reason.is_empty() && reason.len() <= 512 && reason.chars().all(plain) => {
            format!("ERR\t{reason}\n")
        }
        _ => "ERR\tInvalid voice response\n".into(),
    }
}

fn serve(args: &[OsString]) -> Result<()> {
    #[cfg(windows)]
    if let [token] = args {
        let names = crate::pipe_names(token).map_err(|_| BAD)?;
        let commands = crate::pipes::connect(&names).map_err(|_| BAD)?;
        let reply = response(request(commands));
        let mut sink = crate::pipes::replies().ok_or(BAD)?;
        sink.write_all(reply.as_bytes()).map_err(|_| BAD)?;
        return crate::pipes::drain(&sink).map_err(|_| BAD.into());
    }
    if !args.is_empty() {
        return Err(BAD.into());
    }
    let reply = response(request(io::stdin().lock()));
    io::stdout()
        .lock()
        .write_all(reply.as_bytes())
        .map_err(|_| BAD.into())
}

fn cli(args: &[OsString]) -> Result<()> {
    if args[0] == "--manage-v1" {
        return serve(&args[1..]);
    }
    if args[0] == "--models" {
        let mut words: Vec<_> = args[1..]
            .iter()
            .map(|v| v.to_str().map(str::to_owned).ok_or(BAD))
            .collect::<std::result::Result<_, _>>()?;
        if words.is_empty() {
            words.push("list".to_owned());
        }
        let body = registry::command(&words)?;
        return writeln!(io::stdout().lock(), "{}", body.trim_end_matches('\n'))
            .map_err(|_| BAD.into());
    }
    if args.len() != 1 {
        return Err(BAD.into());
    }
    let mut input = String::new();
    io::stdin()
        .take((MAX_REQUEST + 1) as u64)
        .read_to_string(&mut input)
        .map_err(|_| BAD)?;
    if input.len() > MAX_REQUEST {
        return Err(BAD.into());
    }
    let text = input.split_whitespace().collect::<Vec<_>>().join(" ");
    speak(&text, args[0] == "--render")?;
    Ok(())
}

pub fn dispatch() -> bool {
    let mut args = std::env::args_os().skip(1);
    let Some(mode) = args.next() else {
        return false;
    };
    if !matches!(
        mode.to_str(),
        Some("--models" | "--manage-v1" | "--speak" | "--render")
    ) {
        return false;
    }
    std::panic::set_hook(Box::new(|_| std::process::exit(1)));
    let args: Vec<_> = std::iter::once(mode).chain(args).collect();
    if let Err(error) = cli(&args) {
        eprintln!("Voice operation failed. {error}");
        std::process::exit(1);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_channel_has_no_recording_verb_or_arbitrary_process() {
        for command in [
            "",
            "run x",
            "list;echo",
            "dictate",
            "say ",
            "list path",
            "--dictate-v1",
            "say text\ninstall bad",
            "registry file\u{202e}",
        ] {
            assert!(parse(command).is_err(), "{command:?}");
        }
        assert_eq!(
            parse("registry /two words/voices.json").unwrap()[1],
            "/two words/voices.json"
        );
        assert_eq!(parse("say a few words").unwrap()[1], "a few words");
        let pin = "a".repeat(64);
        assert_eq!(
            parse(&format!("install example {pin}")).unwrap(),
            ["install", "example", &pin]
        );
        assert!(parse("install example mismatch").is_err());
    }

    #[test]
    fn incomplete_and_overlong_requests_do_not_select_anything() {
        assert!(request(b"reset".as_slice()).is_err());
        assert!(request(b"reset\r\n".as_slice()).is_err());
        assert!(request(format!("reset {}\n", "x".repeat(MAX_REQUEST)).as_bytes()).is_err());
        assert!(request(b"say \xFF\n".as_slice()).is_err());
        assert!(prompt(&"a".repeat(1025)).is_err());
        assert!(prompt("a\u{202e}b").is_err());
        assert!(prompt("a\nb").is_err());
    }

    #[test]
    fn response_framing_preserves_lists_and_blocks_terminal_injection() {
        assert_eq!(response(Ok("a\tb\nc\td\n".into())), "OK\ta\tb\nc\td\n");
        for bad in ["x\x1b[0m", "x\r", "x\u{2066}"] {
            assert_eq!(response(Ok(bad.into())), "ERR\tInvalid voice response\n");
        }
        assert!(!response(Err("bad\nOK".into())).contains("OK"));
    }

    #[test]
    fn wave_is_finite_mono_pcm_and_does_not_use_a_device() {
        assert!(wave(&[f32::NAN]).is_err());
        let data = wave(&[-1.25, 0.0, 0.25, 1.25]).unwrap();
        let mut reader = hound::WavReader::new(Cursor::new(data)).unwrap();
        assert_eq!(reader.spec().sample_rate, 24_000);
        assert_eq!(reader.spec().channels, 1);
        let actual: Vec<_> = reader.samples::<i16>().map(|s| s.unwrap()).collect();
        assert_eq!(actual, [-32767, 0, 8192, 32767]);
    }
}
