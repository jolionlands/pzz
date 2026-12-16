//! One offline utterance per process. Only the parent receives protocol lines.

mod audio;
mod capture;
mod chotu;
mod decode;
mod manage;
mod output;
#[cfg(windows)]
mod pipes;
mod registry;

use std::env;
use std::ffi::OsString;
use std::io::{self, Write};
use std::path::Path;

#[derive(Debug, PartialEq)]
enum Error {
    Mic,
    Format,
    Device,
    Silent,
    Model,
    Decode,
    Protocol,
}

impl Error {
    fn code(self) -> &'static str {
        match self {
            Self::Mic => "mic",
            Self::Format => "format",
            Self::Device => "device",
            Self::Silent => "silent",
            Self::Model => "model",
            Self::Decode => "decode",
            Self::Protocol => "protocol",
        }
    }
}

type Result<T> = std::result::Result<T, Error>;

fn line(message: std::fmt::Arguments<'_>) -> Result<()> {
    #[cfg(windows)]
    if let Some(mut out) = pipes::replies() {
        return send(&mut *out, message);
    }
    send(&mut io::stdout().lock(), message)
}

fn send(out: &mut impl Write, message: std::fmt::Arguments<'_>) -> Result<()> {
    writeln!(out, "{message}")
        .and_then(|_| out.flush())
        .map_err(|_| Error::Protocol)
}

#[derive(Debug, PartialEq)]
enum Source<'a> {
    Microphone,
    #[cfg(windows)]
    Pipes([String; 2]),
    Wav(&'a Path),
}

#[cfg(any(windows, test))]
fn pipe_names(token: &std::ffi::OsStr) -> Result<[String; 2]> {
    let token = token.to_str().ok_or(Error::Protocol)?;
    if token.len() != 32
        || !token
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
    {
        return Err(Error::Protocol);
    }
    let prefix = format!(r"\\.\pipe\pz-voice-{token}");
    Ok([format!("{prefix}-in"), format!("{prefix}-out")])
}

fn source(args: &[OsString]) -> Result<Source<'_>> {
    match args {
        [arg] if arg == "--dictate-v1" => Ok(Source::Microphone),
        #[cfg(windows)]
        [arg, token] if arg == "--dictate-v1" => Ok(Source::Pipes(pipe_names(token)?)),
        [arg, path] if arg == "--wav" && !path.is_empty() => Ok(Source::Wav(Path::new(path))),
        _ => Err(Error::Protocol),
    }
}

fn run() -> Result<String> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let clip = match source(&args)? {
        Source::Microphone => capture::record(io::stdin())?,
        #[cfg(windows)]
        Source::Pipes(names) => capture::record(pipes::connect(&names)?)?,
        Source::Wav(path) => audio::wav(path)?,
    };
    if lct_engine::kernels::isa() == lct_engine::kernels::Isa::Scalar {
        line(format_args!("DECODING SLOW"))?;
    } else {
        line(format_args!("DECODING"))?;
    }
    decode::transcribe(&clip.speech()?)
}

fn terminal(out: &mut impl Write, result: Result<String>) -> bool {
    match result {
        Ok(text) => send(out, format_args!("TEXT {text}")).is_ok(),
        Err(error) => {
            let _ = send(out, format_args!("ERROR {}", error.code()));
            false
        }
    }
}

// Keep the lock through exit. A meter tick racing EOF must never appear
// after a terminal line, and only one thread may call process::exit.
fn finish(result: Result<String>) -> ! {
    #[cfg(windows)]
    if let Some(mut out) = pipes::replies() {
        let sent = terminal(&mut *out, result);
        let flushed = pipes::drain(&out).is_ok();
        std::process::exit(if sent && flushed { 0 } else { 1 });
    }
    let mut out = io::stdout().lock();
    let sent = terminal(&mut out, result);
    std::process::exit(if sent { 0 } else { 1 });
}

fn main() {
    if manage::dispatch() {
        return;
    }
    std::panic::set_hook(Box::new(|_| finish(Err(Error::Decode))));
    finish(run());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pipe_names_are_local_and_accept_only_a_lowercase_hex_nonce() {
        let token = "0123456789abcdef0123456789abcdef";
        let names = pipe_names(token.as_ref()).unwrap();
        assert_eq!(names[0], format!(r"\\.\pipe\pz-voice-{token}-in"));
        assert_eq!(names[1], format!(r"\\.\pipe\pz-voice-{token}-out"));
        let args = ["--dictate-v1".into(), token.into()];
        #[cfg(windows)]
        assert_eq!(source(&args), Ok(Source::Pipes(names)));
        #[cfg(not(windows))]
        assert_eq!(source(&args), Err(Error::Protocol));
        for bad in [
            token[..31].to_owned(),
            format!("{token}0"),
            token.to_uppercase(),
            token.replace('a', "\\"),
            token.replace('0', "."),
            token.replace('1', "g"),
        ] {
            assert_eq!(pipe_names(bad.as_ref()), Err(Error::Protocol));
        }
    }

    #[test]
    fn only_the_exact_dictation_invocation_selects_a_microphone() {
        assert_eq!(source(&["--dictate-v1".into()]), Ok(Source::Microphone));
        assert_eq!(
            source(&["--wav".into(), "écho test.wav".into()]),
            Ok(Source::Wav(Path::new("écho test.wav")))
        );
        for args in [
            vec![],
            vec!["--dictate".into()],
            vec!["--dictate-v1".into(), "extra".into()],
            vec!["--wav".into()],
            vec!["--wav".into(), "".into()],
        ] {
            assert_eq!(source(&args), Err(Error::Protocol));
        }
    }

    #[test]
    fn every_status_is_flushed_with_a_single_lf() {
        let mut out = io::BufWriter::new(Vec::new());
        send(&mut out, format_args!("READY")).unwrap();
        assert_eq!(out.get_ref(), b"READY\n");
        send(&mut out, format_args!("LEVEL {}", 7)).unwrap();
        assert_eq!(out.get_ref(), b"READY\nLEVEL 7\n");
    }
}
