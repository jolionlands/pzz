use crate::{Error, Result};
use std::{
    fs::File,
    io::{BufReader, Read, Seek},
    path::Path,
};

pub const RATE: usize = 16_000;
pub const SECONDS: usize = 30;
const MAX_FILE: u64 = 64 << 20;

pub struct Clip {
    pub rate: usize,
    pub mono: Vec<f32>,
}

pub fn check_format(rate: usize, channels: usize) -> Result<()> {
    // The engine's sinc filter table scales with the reduced rate ratio.
    // Arbitrary rates relatively prime to 16 kHz could require gigabytes.
    if !matches!(
        rate,
        8000 | 11025
            | 12000
            | 16000
            | 22050
            | 24000
            | 32000
            | 44100
            | 48000
            | 64000
            | 88200
            | 96000
            | 176400
            | 192000
    ) || !(1..=8).contains(&channels)
    {
        return Err(Error::Format);
    }
    Ok(())
}

impl Clip {
    pub fn speech(self) -> Result<Vec<f32>> {
        let pcm = if self.rate == RATE {
            self.mono
        } else {
            lct_engine::wav::resample(&self.mono, self.rate, RATE)
        };
        // Reject silence before the preset normalizes gain. Require 60 ms
        // above -54 dBFS after subtracting the DC component of each window.
        let (windows, _) = pcm.as_chunks::<{ RATE / 50 }>();
        let active = windows.iter().filter(|chunk| {
            let mean = chunk.iter().sum::<f32>() / chunk.len() as f32;
            chunk.iter().map(|s| (s - mean).powi(2)).sum::<f32>()
                > chunk.len() as f32 * 0.002_f32.powi(2)
        });
        if active.take(3).count() < 3 {
            return Err(Error::Silent);
        }
        Ok(pcm)
    }
}

pub fn wav(path: &Path) -> Result<Clip> {
    let meta = path.metadata().map_err(|_| Error::Format)?;
    if !meta.is_file() {
        return Err(Error::Format);
    }
    let file = File::open(path).map_err(|_| Error::Format)?;
    read_wav(BufReader::new(file), meta.len())
}

fn read_wav(mut file: impl Read + Seek, len: u64) -> Result<Clip> {
    if len > MAX_FILE || hound::read_wave_header(&mut file).map_err(|_| Error::Format)? != len {
        return Err(Error::Format);
    }
    file.rewind().map_err(|_| Error::Format)?;
    let wav = hound::WavReader::new(file.take(len)).map_err(|_| Error::Format)?;
    let spec = wav.spec();
    let rate = spec.sample_rate as usize;
    let channels = spec.channels as usize;
    check_format(rate, channels)?;
    let frames = wav.duration() as usize;
    if frames > rate * SECONDS {
        return Err(Error::Format);
    }
    let mono = match (spec.sample_format, spec.bits_per_sample) {
        (hound::SampleFormat::Int, bits @ (8 | 16 | 24 | 32)) => {
            let scale = (1_u32 << (bits - 1)) as f32;
            let samples = wav
                .into_samples::<i32>()
                .map(|s| s.map(|v| v as f32 / scale));
            downmix(samples, frames, channels)?
        }
        (hound::SampleFormat::Float, 32) => downmix(wav.into_samples::<f32>(), frames, channels)?,
        _ => return Err(Error::Format),
    };
    Ok(Clip { rate, mono })
}

fn downmix(
    mut samples: impl Iterator<Item = hound::Result<f32>>,
    frames: usize,
    channels: usize,
) -> Result<Vec<f32>> {
    let mut mono = Vec::with_capacity(frames);
    for _ in 0..frames {
        let mut sum = 0.0;
        for _ in 0..channels {
            let value = samples
                .next()
                .ok_or(Error::Format)?
                .map_err(|_| Error::Format)?;
            if !value.is_finite() {
                return Err(Error::Format);
            }
            sum += value.clamp(-1.0, 1.0);
        }
        mono.push(sum / channels as f32);
    }
    Ok(mono)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn silent_dc_and_clicks_do_not_reach_gain_normalization() {
        for rate in [8000, RATE, 48000] {
            for value in [0.0, 0.25] {
                let mut mono = vec![value; rate];
                assert_eq!(
                    Clip {
                        rate,
                        mono: mono.clone()
                    }
                    .speech(),
                    Err(Error::Silent)
                );
                mono[0] = 1.0;
                assert_eq!(Clip { rate, mono }.speech(), Err(Error::Silent));
            }
        }
    }

    #[test]
    fn resampling_returns_mono_at_16_khz() {
        for rate in [8000, 22050, 44100, 48000, 96000] {
            let mono = (0..rate).map(|i| (i as f32 / 10.0).sin() * 0.1).collect();
            let audio = Clip { rate, mono }.speech().unwrap();
            assert_eq!(audio.len(), RATE);
        }
    }

    fn wav_bytes<T: hound::Sample>(
        spec: hound::WavSpec,
        samples: impl IntoIterator<Item = T>,
    ) -> Vec<u8> {
        let mut file = Cursor::new(Vec::new());
        let mut writer = hound::WavWriter::new(&mut file, spec).unwrap();
        for s in samples {
            writer.write_sample(s).unwrap();
        }
        writer.finalize().unwrap();
        file.into_inner()
    }

    #[test]
    fn wav_downmixes_and_rejects_bad_lengths() {
        let spec = hound::WavSpec {
            channels: 2,
            sample_rate: 44100,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        let file = wav_bytes(spec, [16384i16, -16384, -32768, 0]);
        let len = file.len() as u64;
        let open = |size| read_wav(Cursor::new(&file), size);
        let clip = open(len).unwrap();
        assert_eq!(clip.rate, 44100);
        assert_eq!(clip.mono, [0.0, -0.5]);
        for size in [len - 1, len + 1, MAX_FILE + 1] {
            assert!(matches!(open(size), Err(Error::Format)));
        }
        assert!(matches!(
            read_wav(Cursor::new(&file[..file.len() - 1]), len),
            Err(Error::Format)
        ));
    }

    #[test]
    fn float_wav_is_finite_and_limited_to_thirty_seconds() {
        let spec = hound::WavSpec {
            channels: 1,
            sample_rate: 8000,
            bits_per_sample: 32,
            sample_format: hound::SampleFormat::Float,
        };
        let open = |value, n| {
            let bytes = wav_bytes(spec, std::iter::repeat_n(value, n));
            let len = bytes.len() as u64;
            read_wav(Cursor::new(bytes), len)
        };
        let max = spec.sample_rate as usize * SECONDS;
        assert_eq!(open(0.1_f32, max).unwrap().mono.len(), max);
        assert!(matches!(open(0.1, max + 1), Err(Error::Format)));
        assert!(matches!(open(f32::NAN, 1), Err(Error::Format)));
        assert!(matches!(open(f32::INFINITY, 1), Err(Error::Format)));
    }

    #[test]
    fn rejects_unsupported_rates_and_channels() {
        for rate in [0, 1, 15999, 47999, 192001, usize::MAX] {
            assert_eq!(check_format(rate, 1), Err(Error::Format));
        }
        for channels in [0, 9, usize::MAX] {
            assert_eq!(check_format(RATE, channels), Err(Error::Format));
        }
    }
}
