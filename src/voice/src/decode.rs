use crate::{Error, Result, audio::RATE};
use lct_engine::{
    lct2,
    lmdec::{self, LmOpts},
    model::{Kernel, Model},
    spm::Spm,
    tlm::Tlm,
};
use sha2::{Digest, Sha256};
use std::{env, fmt::Write, fs::File, io::Read, path::Path};

// Each parser consumes the bytes we hashed. A pathname can change after a
// successful check, even when the replacement has exactly the same length.
fn asset(dir: &Path, name: &str, size: usize, expected: &str) -> Result<Vec<u8>> {
    let path = dir.join(name);
    if !path.is_file() {
        return Err(Error::Model);
    }
    let mut file = File::open(path).map_err(|_| Error::Model)?;
    let meta = file.metadata().map_err(|_| Error::Model)?;
    if !meta.is_file() || meta.len() != size as u64 {
        return Err(Error::Model);
    }
    let mut bytes = vec![0; size];
    file.read_exact(&mut bytes).map_err(|_| Error::Model)?;
    if file.read(&mut [0]).map_err(|_| Error::Model)? != 0 {
        return Err(Error::Model);
    }
    verify(&bytes, expected)?;
    Ok(bytes)
}

fn verify(bytes: &[u8], expected: &str) -> Result<()> {
    let mut digest = String::with_capacity(64);
    for byte in Sha256::digest(bytes) {
        write!(digest, "{byte:02x}").map_err(|_| Error::Model)?;
    }
    if digest != expected {
        return Err(Error::Model);
    }
    Ok(())
}

fn tokenizer(pieces: Vec<u8>) -> Result<Spm> {
    Spm::parse(&pieces).map_err(|_| Error::Model)
}

pub fn transcribe(samples: &[f32]) -> Result<String> {
    let exe = env::current_exe().map_err(|_| Error::Model)?;
    let dir = exe.parent().ok_or(Error::Model)?;
    let preset = LmOpts::en();
    // Each of the preset's three offsets can be encoded independently.
    lct_engine::kernels::set_threads(preset.offsets.len());
    let acoustic = asset(
        dir,
        "miskal-en.lct2",
        5_854_208,
        "4e33219daf775b16fc2ea7decd5d8c689e833d67d9ad525382e9876e75b1030e",
    )?;
    let container = lct2::parse_owned(acoustic).map_err(|_| Error::Model)?;
    let model = Model::from_lct(container, Kernel::Int8, false).map_err(|_| Error::Model)?;
    lct2::trim_heap();

    let language = asset(
        dir,
        "miskal-en-lm.tlm",
        1_881_486,
        "f1fb40d83faffa30197b8da262674967e274bce09cd88d2cea32729e2ae0053f",
    )?;
    let lm = Tlm::parse(&language, Kernel::Int8).map_err(|_| Error::Model)?;
    drop(language);

    let pieces = asset(
        dir,
        "spm-en-1024-v1.model",
        15_934,
        "277660be595c3c99abecbcc7b5375507920cf76a6a6d7f765389cd3331f74d4f",
    )?;
    let spm = tokenizer(pieces)?;
    if model.cfg.sample_rate != RATE
        || model.rnnt.is_none()
        || model.cfg.vocab_size != lm.cfg.vocab
        || model.cfg.vocab_size != spm.len()
    {
        return Err(Error::Model);
    }
    let ids = lmdec::decode(&model, Some(&lm), samples, &preset);
    transcript(&spm.decode(&ids))
}

fn transcript(raw: &str) -> Result<String> {
    let text = raw.trim();
    if text.is_empty() {
        return Err(Error::Silent);
    }
    if text.len() > 4096
        || text.chars().any(|c| {
            c.is_control()
                || matches!(c,
                '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{2028}'..='\u{202e}' |
                '\u{2066}'..='\u{206f}' | '\u{feff}')
        })
    {
        return Err(Error::Decode);
    }
    Ok(text.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replacing_a_verified_model_cannot_change_loaded_tokens() {
        use std::fs;
        let dir = env::temp_dir().join(format!("pz-voice-model-swap-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("tokens.model");
        let old = dir.join("old.model");
        // Two valid, equal-length SentencePiece vocabularies, one token each.
        fs::write(&path, b"\x0a\x03\x0a\x01a").unwrap();
        let checked = asset(
            &dir,
            "tokens.model",
            5,
            "0733535cc638c8250974cfa5be1a7b81ab8b28bdc178159704bff7924e1549ad",
        )
        .unwrap();
        fs::rename(&path, &old).unwrap();
        fs::write(&path, b"\x0a\x03\x0a\x01b").unwrap();
        let decoded = tokenizer(checked).unwrap().decode(&[0]);
        fs::remove_file(path).unwrap();
        fs::remove_file(old).unwrap();
        fs::remove_dir(dir).unwrap();
        assert_eq!(decoded, "a");
    }

    #[test]
    fn sha256_rejects_equal_length_corruption() {
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        assert_eq!(verify(b"abc".as_slice(), expected), Ok(()));
        assert_eq!(verify(b"abd".as_slice(), expected), Err(Error::Model));
    }

    #[test]
    fn transcript_is_one_plain_utf8_line() {
        assert_eq!(transcript("  café  ").unwrap(), "café");
        assert_eq!(transcript("\n  "), Err(Error::Silent));
        for c in [
            '\n', '\r', '\t', '\0', '\x1b', '\x7f', '\u{85}', '\u{2028}', '\u{202e}', '\u{2066}',
            '\u{feff}',
        ] {
            assert_eq!(transcript(&format!("a{c}b")), Err(Error::Decode));
        }
    }

    #[test]
    fn transcript_limit_counts_bytes() {
        let boundary = "é".repeat(2048);
        assert_eq!(transcript(&boundary).unwrap(), boundary);
        assert_eq!(transcript(&(boundary + "a")), Err(Error::Decode));
    }
}
