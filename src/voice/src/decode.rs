use crate::registry;
use crate::{Error, Result, audio::RATE};
use lct_engine::{
    lct2,
    lmdec::{self, LmOpts},
    model::{Kernel, Model},
    spm::Spm,
    tlm::Tlm,
};

// The registry checks sizes and SHA-256 before returning owned model bytes.
// Never reopen a model after it was verified.
fn tokenizer(pieces: Vec<u8>) -> Result<Spm> {
    Spm::parse(&pieces).map_err(|_| Error::Model)
}

pub fn transcribe(samples: &[f32]) -> Result<String> {
    let mut selected = registry::selected("stt").map_err(|_| Error::Model)?;
    if selected.engine != "miskal-en" {
        return Err(Error::Model);
    }
    let mut preset = LmOpts::en();
    let acoustic = selected.assets.remove("acoustic").ok_or(Error::Model)?;
    let pieces = selected.assets.remove("tokens").ok_or(Error::Model)?;
    let language = selected.assets.remove("lm");
    if language.is_none() {
        preset.lm_weight = 0.0;
        preset.offsets.truncate(1);
    }
    lct_engine::kernels::set_threads(preset.offsets.len());
    let container = lct2::parse_owned(acoustic).map_err(|_| Error::Model)?;
    let model = Model::from_lct(container, Kernel::Int8, false).map_err(|_| Error::Model)?;
    lct2::trim_heap();

    let lm = language
        .as_deref()
        .map(|data| Tlm::parse(data, Kernel::Int8).map_err(|_| Error::Model))
        .transpose()?;
    drop(language);
    let spm = tokenizer(pieces)?;
    if model.cfg.sample_rate != RATE
        || model.rnnt.is_none()
        || lm
            .as_ref()
            .is_some_and(|m| model.cfg.vocab_size != m.cfg.vocab)
        || model.cfg.vocab_size != spm.len()
    {
        return Err(Error::Model);
    }
    let ids = lmdec::decode(&model, lm.as_ref(), samples, &preset);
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
    fn tokenizer_consumes_owned_data() {
        let pieces = b"\x0a\x03\x0a\x01a".to_vec();
        assert_eq!(tokenizer(pieces).unwrap().decode(&[0]), "a");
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
