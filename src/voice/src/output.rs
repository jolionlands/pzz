//! Play one bounded utterance using the current default device.
mod native;
pub use native::system;

use cpal::{
    Device, FromSample, SampleFormat, SizedSample, Stream, StreamConfig,
    traits::{DeviceTrait, HostTrait, StreamTrait},
};
use std::{
    sync::mpsc::{self, RecvTimeoutError, SyncSender},
    time::Duration,
};

const SECONDS: usize = 120;
const MAX_RATE: usize = 48_000;
const STALL: Duration = Duration::from_secs(3);
const DEVICE: &str = "Check the default audio output device";
const FORMAT: &str = "Unsupported audio output format";
const AUDIO: &str = "Invalid speech audio";

struct Speech {
    mono: Vec<f32>,
    rate: u32,
    // Numerator of the source frame index, in units of 1 / device_rate.
    phase: u64,
}

impl Speech {
    fn new(samples: &[f32], rate: u32) -> Result<Self, String> {
        if !(8000..=MAX_RATE).contains(&(rate as usize))
            || samples.is_empty()
            || samples.len() > rate as usize * SECONDS
            || samples.iter().any(|x| !x.is_finite())
        {
            return Err(AUDIO.into());
        }
        Ok(Self {
            mono: samples.iter().map(|x| x.clamp(-1., 1.)).collect(),
            rate,
            phase: 0,
        })
    }

    // Linear interpolation with an exact rational clock across callbacks.
    // Return the number of frames in the final buffer, just once.
    fn fill<T: SizedSample + FromSample<f32>>(
        &mut self,
        data: &mut [T],
        config: &StreamConfig,
    ) -> Option<usize> {
        let rate = u64::from(config.sample_rate);
        let end = self.mono.len() as u64 * rate;
        let channels = usize::from(config.channels);
        if self.phase >= end {
            data.fill(T::EQUILIBRIUM);
            return None;
        }
        for (index, frame) in data.chunks_exact_mut(channels).enumerate() {
            let i = (self.phase / rate) as usize;
            let t = (self.phase % rate) as f32 / rate as f32;
            let a = self.mono[i];
            let b = self.mono.get(i + 1).copied().unwrap_or(a);
            // +1.0 maps one past the end of CPAL's packed 24-bit range.
            frame.fill(T::from_sample(
                (a + (b - a) * t).clamp(-1., 1.0f32.next_down()),
            ));
            self.phase += u64::from(self.rate);
            if self.phase >= end {
                let frames = index + 1;
                data[frames * channels..].fill(T::EQUILIBRIUM);
                return Some(frames);
            }
        }
        None
    }
}

fn stream<T: SizedSample + FromSample<f32>>(
    device: &Device,
    config: StreamConfig,
    mut speech: Speech,
    events: SyncSender<Result<Duration, ()>>,
) -> Result<Stream, String> {
    let errors = events.clone();
    device
        .build_output_stream(
            config,
            move |data: &mut [T], info| {
                if let Some(frames) = speech.fill(data, &config) {
                    // CPAL timestamps refer to the first frame in the buffer.
                    let ts = info.timestamp();
                    let queued = ts.playback.duration_since(ts.callback);
                    let tail = Duration::from_secs_f64(frames as f64 / config.sample_rate as f64);
                    let _ = events.try_send(Ok(queued.saturating_add(tail)));
                }
            },
            move |_| {
                let _ = errors.try_send(Err(()));
            },
            None,
        )
        .map_err(|_| DEVICE.into())
}

pub fn play(samples: &[f32], rate: u32) -> Result<(), String> {
    let speech = Speech::new(samples, rate)?;
    let device = cpal::default_host().default_output_device().ok_or(DEVICE)?;
    let supported = device.default_output_config().map_err(|_| DEVICE)?;
    let config = supported.config();
    if !(8000..=384_000).contains(&config.sample_rate) || !(1..=32).contains(&config.channels) {
        return Err(FORMAT.into());
    }
    let build = match supported.sample_format() {
        SampleFormat::F32 => stream::<f32>,
        SampleFormat::F64 => stream::<f64>,
        SampleFormat::I8 => stream::<i8>,
        SampleFormat::I16 => stream::<i16>,
        SampleFormat::I24 => stream::<cpal::I24>,
        SampleFormat::I32 => stream::<i32>,
        SampleFormat::I64 => stream::<i64>,
        SampleFormat::U8 => stream::<u8>,
        SampleFormat::U16 => stream::<u16>,
        SampleFormat::U24 => stream::<cpal::U24>,
        SampleFormat::U32 => stream::<u32>,
        SampleFormat::U64 => stream::<u64>,
        _ => return Err(FORMAT.into()),
    };
    // One completion and one possible device error. Never block a callback.
    let (tx, rx) = mpsc::sync_channel(2);
    let stream = build(&device, config, speech, tx)?;
    stream.play().map_err(|_| DEVICE)?;
    let duration = Duration::from_secs_f64(samples.len() as f64 / rate as f64);
    drain(&rx, duration + STALL)
}

fn drain(events: &mpsc::Receiver<Result<Duration, ()>>, timeout: Duration) -> Result<(), String> {
    match events.recv_timeout(timeout) {
        Ok(Ok(delay)) if delay <= STALL => match events.recv_timeout(delay) {
            Err(RecvTimeoutError::Timeout) => Ok(()),
            _ => Err(DEVICE.into()),
        },
        _ => Err(DEVICE.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cpal::BufferSize;

    fn config(sample_rate: u32, channels: u16) -> StreamConfig {
        StreamConfig {
            channels,
            sample_rate,
            buffer_size: BufferSize::Default,
        }
    }

    #[test]
    fn reject_bad_speech_before_device_access() {
        for samples in [&[][..], &[f32::NAN], &[f32::INFINITY], &[f32::NEG_INFINITY]] {
            assert!(Speech::new(samples, 24_000).is_err());
        }
        for rate in [0, 7999, u32::MAX] {
            assert!(Speech::new(&[0.0], rate).is_err());
        }
        assert!(Speech::new(&vec![0.; 8000 * SECONDS + 1], 8000).is_err());
    }

    #[test]
    fn stereo_upsampling_crosses_callbacks_and_clears_the_tail() {
        let mut speech = Speech::new(&[-0.5, 0.5, 0.], 24_000).unwrap();
        let cfg = config(48_000, 2);
        let mut data = [1.0f32; 8];
        assert_eq!(speech.fill(&mut data, &cfg), None);
        assert_eq!(data, [-0.5, -0.5, 0., 0., 0.5, 0.5, 0.25, 0.25]);
        assert_eq!(speech.fill(&mut data, &cfg), Some(2));
        assert_eq!(data, [0.; 8]);
        data.fill(1.);
        assert_eq!(speech.fill(&mut data, &cfg), None);
        assert_eq!(data, [0.; 8]);
    }

    #[test]
    fn fractional_rates_accumulate_no_drift() {
        for rate in [8000, 16_000, 44_100, 48_000, 192_000, 384_000] {
            let cfg = config(rate, 1);
            let mut speech = Speech::new(&[0.5; 24_001], 24_000).unwrap();
            let mut data = [0i16; 257];
            let expected = (24_001u64 * u64::from(rate)).div_ceil(24_000) as usize;
            for i in 0..expected.div_ceil(data.len()) {
                if let Some(n) = speech.fill(&mut data, &cfg) {
                    assert_eq!(i * data.len() + n, expected);
                    assert!(data[..n].iter().all(|&x| x == 16384));
                    assert!(data[n..].iter().all(|&x| x == 0));
                } else {
                    assert!((i + 1) * data.len() < expected);
                }
            }
        }
    }

    #[test]
    fn clips_before_interpolation_and_respects_unsigned_silence() {
        let mut speech = Speech::new(&[-f32::MAX, f32::MAX], 24_000).unwrap();
        let mut data = [cpal::U24::new(0).unwrap(); 5];
        assert_eq!(speech.fill(&mut data, &config(48_000, 1)), Some(4));
        assert_eq!(
            data.map(|x| x.inner()),
            [0, 8388608, 16777215, 16777215, 8388608]
        );
    }

    #[test]
    fn lost_device_and_timeouts_are_errors_even_while_draining() {
        let (tx, rx) = mpsc::sync_channel(2);
        assert!(drain(&rx, Duration::ZERO).is_err());
        tx.send(Ok(Duration::MAX)).unwrap();
        assert!(drain(&rx, STALL).is_err());
        tx.send(Err(())).unwrap();
        assert!(drain(&rx, STALL).is_err());
        tx.send(Ok(STALL)).unwrap();
        tx.send(Err(())).unwrap();
        assert!(drain(&rx, STALL).is_err());
        tx.send(Ok(Duration::ZERO)).unwrap();
        assert_eq!(drain(&rx, STALL), Ok(()));
    }
}
