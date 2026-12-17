use crate::{
    Error, Result,
    audio::{Clip, SECONDS, check_format},
    finish, line,
};
use cpal::{
    Device, ErrorKind, FromSample, Sample, SampleFormat, SizedSample, Stream, StreamConfig,
    traits::{DeviceTrait, HostTrait, StreamTrait},
};
use std::{
    io::Read,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicI16, Ordering::Relaxed},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

const TICK: Duration = Duration::from_millis(100);
const STALL: Duration = Duration::from_secs(3);
const NO_FRAMES: i16 = -1;

/// cpal reports glitches through the same callback as a lost device. WASAPI
/// flags a discontinuity whenever a capture packet arrives late, which some
/// microphone arrays do in their first second. The stream keeps running after
/// these, and the clip only loses the late samples.
fn fatal(kind: ErrorKind) -> bool {
    !matches!(
        kind,
        ErrorKind::Xrun | ErrorKind::DeviceChanged | ErrorKind::RealtimeDenied
    )
}

struct Input {
    owner: thread::Thread,
    stop: AtomicBool,
    failed: AtomicBool,
    glitched: AtomicBool,
    peak: AtomicI16,
    // Only the callback accesses this buffer until the stream has been dropped.
    mono: Mutex<Vec<f32>>,
}

impl Input {
    fn new() -> Self {
        Self {
            owner: thread::current(),
            stop: AtomicBool::new(false),
            failed: AtomicBool::new(false),
            glitched: AtomicBool::new(false),
            peak: AtomicI16::new(NO_FRAMES),
            mono: Mutex::default(),
        }
    }

    fn fail(&self) {
        self.failed.store(true, Relaxed);
        self.owner.unpark();
    }

    // The parent discards stderr. A manual run of the helper shows the
    // backend's reason, which the protocol's `device` code cannot carry.
    fn report(&self, error: &cpal::Error) {
        if fatal(error.kind()) {
            eprintln!("pz-voice: capture stopped: {error}");
            self.fail();
        } else if !self.glitched.swap(true, Relaxed) {
            eprintln!("pz-voice: capture continues after: {error}");
        }
    }

    fn commands(self: Arc<Self>, mut pipe: impl Read) {
        let mut byte = [0];
        if pipe.read_exact(&mut byte).is_ok() && byte[0] == b'S' {
            self.stop.store(true, Relaxed);
            self.owner.unpark();
            // Keep watching through model loading and decoding. EOF means
            // the parent has gone away, a second command is invalid.
            let _ = pipe.read_exact(&mut byte);
        }
        finish(Err(Error::Protocol));
    }

    fn listen(&self, start: Instant) -> Result<()> {
        let deadline = start + Duration::from_secs(SECONDS as u64);
        let mut last_frame = start;
        let mut ready = false;
        let mut next = start + STALL;
        loop {
            let now = Instant::now();
            if self.failed.load(Relaxed) || now.duration_since(last_frame) >= STALL {
                return Err(Error::Device);
            }
            if self.peak.load(Relaxed) != NO_FRAMES {
                last_frame = now;
                if !ready {
                    line(format_args!("READY"))?;
                    ready = true;
                    next = now + TICK;
                }
            }
            if self.stop.load(Relaxed) || now >= deadline {
                return if ready { Ok(()) } else { Err(Error::Silent) };
            }
            if now >= next {
                let level = self.peak.swap(NO_FRAMES, Relaxed).max(0);
                line(format_args!("LEVEL {level}"))?;
                next += TICK;
            }
            thread::park_timeout(next.min(deadline).saturating_duration_since(Instant::now()));
        }
    }
}

// A driver may block while opening the stream or joining its callback thread
// on drop. A stuck backend must not keep a microphone or this child alive.
fn watchdog() -> Result<mpsc::Sender<Duration>> {
    let (arm, timer) = mpsc::channel();
    thread::Builder::new()
        .spawn(move || {
            let mut timeout = Duration::from_secs(9);
            loop {
                match timer.recv_timeout(timeout) {
                    Ok(next) => timeout = next,
                    Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    Err(mpsc::RecvTimeoutError::Timeout) => finish(Err(Error::Device)),
                }
            }
        })
        .map_err(|_| Error::Device)?;
    Ok(arm)
}

pub fn record(commands: impl Read + Send + 'static) -> Result<Clip> {
    let input = Arc::new(Input::new());
    let control = input.clone();
    thread::Builder::new()
        .spawn(move || control.commands(commands))
        .map_err(|_| Error::Protocol)?;
    let guard = watchdog()?;
    let device = cpal::default_host()
        .default_input_device()
        .ok_or(Error::Mic)?;
    let supported = device.default_input_config().map_err(|_| Error::Mic)?;
    let config = supported.config();
    let rate = config.sample_rate as usize;
    check_format(rate, config.channels as usize)?;
    *input.mono.lock().map_err(|_| Error::Device)? = Vec::with_capacity(rate * SECONDS);
    let build = match supported.sample_format() {
        SampleFormat::F32 => stream::<f32>,
        SampleFormat::F64 => stream::<f64>,
        SampleFormat::I8 => stream::<i8>,
        SampleFormat::I16 => stream::<i16>,
        SampleFormat::I24 => stream::<cpal::I24>,
        SampleFormat::I32 => stream::<i32>,
        SampleFormat::U8 => stream::<u8>,
        SampleFormat::U16 => stream::<u16>,
        SampleFormat::U24 => stream::<cpal::U24>,
        SampleFormat::U32 => stream::<u32>,
        _ => return Err(Error::Format),
    };
    let stream = build(&device, config, input.clone())?;
    let start = Instant::now();
    let result = if input.stop.load(Relaxed) {
        Err(Error::Silent)
    } else {
        stream.play().map_err(|_| Error::Mic).and_then(|_| {
            guard
                .send(Duration::from_secs(SECONDS as u64 + 1))
                .map_err(|_| Error::Device)?;
            input.listen(start)
        })
    };
    input.stop.store(true, Relaxed);
    guard
        .send(Duration::from_secs(1))
        .map_err(|_| Error::Device)?;
    drop(stream);
    result?;
    if input.failed.load(Relaxed) {
        return Err(Error::Device);
    }
    let mono = std::mem::take(&mut *input.mono.lock().map_err(|_| Error::Device)?);
    Ok(Clip { rate, mono })
}

fn stream<T: SizedSample>(
    device: &Device,
    config: StreamConfig,
    input: Arc<Input>,
) -> Result<Stream>
where
    f32: FromSample<T>,
{
    let errors = input.clone();
    let channels = config.channels as usize;
    let limit = config.sample_rate as usize * SECONDS;
    device
        .build_input_stream(
            config,
            move |data: &[T], _| {
                if input.stop.load(Relaxed) || input.failed.load(Relaxed) {
                    return;
                }
                let Ok(mut mono) = input.mono.lock() else {
                    return input.fail();
                };
                match append(&mut mono, data, channels, limit) {
                    Ok(level) => {
                        if level != NO_FRAMES && input.peak.fetch_max(level, Relaxed) == NO_FRAMES {
                            input.owner.unpark();
                        }
                    }
                    Err(_) => input.fail(),
                }
            },
            move |error| errors.report(&error),
            None,
        )
        .map_err(|_| Error::Mic)
}

fn append<T: Sample>(out: &mut Vec<f32>, data: &[T], channels: usize, limit: usize) -> Result<i16>
where
    f32: FromSample<T>,
{
    if !data.len().is_multiple_of(channels) {
        return Err(Error::Device);
    }
    let mut peak = 0.0_f32;
    let before = out.len();
    for frame in data.chunks_exact(channels).take(limit - before) {
        let mut sum = 0.0;
        for &sample in frame {
            let value = f32::from_sample(sample);
            if !value.is_finite() {
                return Err(Error::Device);
            }
            sum += value.clamp(-1.0, 1.0);
        }
        let value = sum / channels as f32;
        peak = peak.max(value.abs());
        out.push(value);
    }
    if before == out.len() {
        return Ok(NO_FRAMES);
    }
    // Map peaks from -60 dBFS to full scale onto the 0..100 meter.
    Ok(((1.0 + peak.log10() / 3.0) * 100.0)
        .clamp(0.0, 100.0)
        .round() as i16)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stop_before_the_first_frame_does_not_start_decoding() {
        let input = Input::new();
        input.stop.store(true, Relaxed);
        assert_eq!(input.listen(Instant::now()), Err(Error::Silent));
    }

    #[test]
    fn a_stalled_or_failed_device_does_not_report_ready() {
        let input = Input::new();
        assert_eq!(input.listen(Instant::now() - STALL), Err(Error::Device));
        input.fail();
        assert_eq!(input.listen(Instant::now()), Err(Error::Device));
    }

    #[test]
    fn a_capture_glitch_or_reroute_keeps_recording() {
        let input = Input::new();
        for kind in [
            ErrorKind::Xrun,
            ErrorKind::DeviceChanged,
            ErrorKind::RealtimeDenied,
        ] {
            input.report(&kind.into());
        }
        assert!(!input.failed.load(Relaxed));
        input.peak.store(40, Relaxed);
        input.stop.store(true, Relaxed);
        assert_eq!(input.listen(Instant::now()), Ok(()));
    }

    #[test]
    fn a_lost_or_invalidated_stream_stops_recording() {
        for kind in [
            ErrorKind::DeviceNotAvailable,
            ErrorKind::StreamInvalidated,
            ErrorKind::BackendError,
            ErrorKind::Other,
        ] {
            let input = Input::new();
            input.report(&kind.into());
            assert!(input.failed.load(Relaxed));
            assert_eq!(input.listen(Instant::now()), Err(Error::Device));
        }
    }

    #[test]
    fn capture_downmixes_without_growing_past_the_limit() {
        let mut out = Vec::with_capacity(2);
        assert_eq!(append(&mut out, &[] as &[i16], 2, 2), Ok(NO_FRAMES));
        assert_eq!(append(&mut out, &[16384_i16, -16384], 2, 2), Ok(0));
        assert_eq!(append(&mut out, &[32768_u16, 0, 0, 0], 2, 2), Ok(90));
        assert_eq!(append(&mut out, &[1.0_f32, 1.0], 2, 2), Ok(NO_FRAMES));
        assert_eq!(out, [0.0, -0.5]);
    }

    #[test]
    fn malformed_frames_and_invalid_floats_fail_capture() {
        let mut out = Vec::new();
        for values in [&[f32::NAN, 0.0][..], &[f32::INFINITY, 0.0], &[0.0]] {
            assert_eq!(append(&mut out, values, 2, 2), Err(Error::Device));
        }
        assert!(out.is_empty());
    }

    #[test]
    fn meter_clamps_peak_and_reports_quiet_input() {
        let mut out = Vec::new();
        assert_eq!(append(&mut out, &[1.2_f32, -2.0], 1, 4), Ok(100));
        assert_eq!(append(&mut out, &[0.01_f32], 1, 4), Ok(33));
        assert_eq!(append(&mut out, &[0.0_f32], 1, 4), Ok(0));
        assert_eq!(out, [1.0, -1.0, 0.01, 0.0]);
    }
}
