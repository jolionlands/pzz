//! Chotu v0.3 streaming synthesis. Only the runtime is executable.
//! All model inputs come from the registry's verified, in-memory buffers.
mod english;
mod onnx;
mod runtime;

use TensorElementType::{Float32, Int64};
use ort::{
    session::{Session, SessionInputValue},
    value::{DynValue, Outlet, Tensor, TensorElementType, TensorRef},
};
use std::collections::BTreeMap;

type Result<T> = std::result::Result<T, String>;
const MAX_SAMPLES: usize = 24_000 * 120;
const BAD_GRAPH: &str = "Expected a Chotu v0.3 streaming graph";
const BAD_TENSOR: &str = "Invalid Chotu tensor";
const BAD_VOICE: &str = "Expected a Chotu voice with 224 finite float32 values";

// These shapes bound allocation independently of the graph's metadata. The
// output for each state becomes the next window's input without a data copy.
const STATES: [(&str, TensorElementType, &[i64]); 9] = [
    ("enc_kv", Float32, &[4, 2, 1, 4, 60, 24]),
    ("dec_kv", Float32, &[4, 2, 1, 4, 122, 40]),
    ("enc_pos", Int64, &[1]),
    ("dec_pos", Int64, &[1]),
    ("stem_buf", Float32, &[1, 88, 3]),
    ("conv_buf", Float32, &[1, 120, 90]),
    ("phase_state", Float32, &[1]),
    ("ola_tail", Float32, &[1, 212]),
    ("noise_pos", Int64, &[1]),
];

fn voice_vector(bytes: &[u8]) -> Result<Vec<f32>> {
    if bytes.len() != 224 * 4 {
        return Err(BAD_VOICE.into());
    }
    let mut voice = Vec::with_capacity(224);
    for b in bytes.as_chunks::<4>().0 {
        let v = f32::from_le_bytes(*b);
        if !v.is_finite() {
            return Err(BAD_VOICE.into());
        }
        voice.push(v);
    }
    Ok(voice)
}

fn signature(session: &Session) -> Result<()> {
    fn matches(port: &Outlet, name: &str, ty: TensorElementType, shape: &[i64]) -> bool {
        port.name() == name
            && port.dtype().tensor_type() == Some(ty)
            && port.dtype().tensor_shape().is_some_and(|s| &s[..] == shape)
    }
    let inputs = session.inputs();
    let outputs = session.outputs();
    if inputs.len() != 3 + STATES.len()
        || outputs.len() != 1 + STATES.len()
        || !matches(&inputs[0], "phoneme_chunk", Int64, &[1, -1])
        || !matches(&inputs[1], "voice_vec", Float32, &[1, 224])
        || !matches(&inputs[2], "commit_len", Int64, &[1])
        || !(matches(&outputs[0], "audio_chunk", Float32, &[-1, -1])
            || matches(&outputs[0], "audio_chunk", Float32, &[1, -1]))
    {
        return Err(BAD_GRAPH.into());
    }
    for (i, (name, ty, shape)) in STATES.into_iter().enumerate() {
        let output = &outputs[i + 1];
        // Chotu exports some state output dimensions as symbolic. Require the
        // exact corresponding input dimensions on every materialized output.
        if !matches(&inputs[i + 3], name, ty, shape)
            || output.name().strip_prefix("new_") != Some(name)
            || output.dtype().tensor_type() != Some(ty)
            || !output.dtype().tensor_shape().is_some_and(|s| {
                s.len() == shape.len() && s.iter().zip(shape).all(|(a, b)| *a == -1 || a == b)
            })
        {
            return Err(BAD_GRAPH.into());
        }
    }
    Ok(())
}

fn initial_state() -> Result<Vec<DynValue>> {
    STATES
        .into_iter()
        .map(|(_, ty, shape)| {
            let n = shape.iter().product::<i64>() as usize;
            if ty == Int64 {
                Tensor::from_array((shape, vec![0_i64; n])).map(Tensor::into_dyn)
            } else {
                Tensor::from_array((shape, vec![0_f32; n])).map(Tensor::into_dyn)
            }
            .map_err(|_| BAD_TENSOR.into())
        })
        .collect()
}

fn check_state(state: &[DynValue]) -> Result<()> {
    if state.len() != STATES.len() {
        return Err(BAD_TENSOR.into());
    }
    for (value, (_, ty, shape)) in state.iter().zip(STATES) {
        let valid = if ty == Int64 {
            value
                .try_extract_tensor::<i64>()
                .is_ok_and(|(s, data)| &s[..] == shape && data.iter().all(|x| *x >= 0))
        } else {
            value
                .try_extract_tensor::<f32>()
                .is_ok_and(|(s, data)| &s[..] == shape && data.iter().all(|x| x.is_finite()))
        };
        if !valid {
            return Err(BAD_TENSOR.into());
        }
    }
    Ok(())
}

fn append_audio(pcm: &mut Vec<f32>, shape: &[i64], samples: &[f32]) -> Result<()> {
    if samples.len() > MAX_SAMPLES.saturating_sub(pcm.len()) {
        return Err("Chotu speech exceeds 120 seconds".into());
    }
    if shape != [1, samples.len() as i64] || samples.iter().any(|x| !x.is_finite() || x.abs() > 1.0)
    {
        return Err("Invalid Chotu audio".into());
    }
    pcm.extend_from_slice(samples);
    Ok(())
}

fn render(
    session: &mut Session,
    voice: &Tensor<f32>,
    ids: &[i64],
    pcm: &mut Vec<f32>,
) -> Result<()> {
    let mut state = initial_state()?;
    // Commit eight phonemes at a time with up to eight more for lookahead.
    for start in (0..ids.len()).step_by(8) {
        let chunk = &ids[start..ids.len().min(start + 16)];
        let count = [chunk.len().min(8) as i64];
        let mut inputs: Vec<SessionInputValue> = Vec::with_capacity(3 + STATES.len());
        inputs.push(
            TensorRef::from_array_view(([1, chunk.len()], chunk))
                .map_err(|_| BAD_TENSOR)?
                .into(),
        );
        inputs.push(voice.into());
        inputs.push(
            TensorRef::from_array_view(([1], &count[..]))
                .map_err(|_| BAD_TENSOR)?
                .into(),
        );
        inputs.extend(state.drain(..).map(SessionInputValue::from));
        let outputs = session
            .run(inputs.as_slice())
            .map_err(|_| "Chotu inference failed")?;
        let mut outputs = outputs.into_iter();
        let (_, audio) = outputs.next().ok_or(BAD_TENSOR)?;
        let (shape, samples) = audio.try_extract_tensor::<f32>().map_err(|_| BAD_TENSOR)?;
        append_audio(pcm, shape, samples)?;
        state.extend(outputs.map(|(_, value)| value));
        check_state(&state)?;
    }
    Ok(())
}

/// Return mono samples at 24 kHz. The caller controls playback or WAV output.
pub fn synthesize(assets: &BTreeMap<String, Vec<u8>>, text: &str) -> Result<Vec<f32>> {
    let asset = |name: &str| {
        assets
            .get(name)
            .map(Vec::as_slice)
            .filter(|b| !b.is_empty())
            .ok_or_else(|| format!("Missing Chotu {name} asset"))
    };
    let graph = asset("model")?;
    onnx::self_contained(graph)?;
    let voice = voice_vector(asset("voice")?)?;
    let prompts = english::prompts(asset("vocab")?, asset("lexicon")?, text)?;
    let mut session = Session::builder(runtime::environment()?)
        .map_err(|_| BAD_GRAPH)?
        .with_config_entry("session.load_model_format", "ONNX")
        .map_err(|_| BAD_GRAPH)?
        .with_intra_threads(2)
        .map_err(|_| BAD_GRAPH)?
        .with_inter_threads(1)
        .map_err(|_| BAD_GRAPH)?
        .commit_from_memory(graph)
        .map_err(|_| BAD_GRAPH)?;
    signature(&session)?;
    let voice = Tensor::from_array(([1, 224], voice)).map_err(|_| BAD_VOICE)?;
    let mut pcm = Vec::new();
    for ids in prompts {
        render(&mut session, &voice, &ids, &mut pcm)?;
    }
    if !pcm.iter().any(|x| x.abs() > 0.001) {
        return Err("Chotu returned silent audio".into());
    }
    Ok(pcm)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn voice_is_exact_little_endian_finite_f32() {
        let mut bytes = vec![0; 224 * 4];
        bytes[..4].copy_from_slice(&0.5_f32.to_le_bytes());
        assert_eq!(voice_vector(&bytes).unwrap()[0], 0.5);
        assert!(voice_vector(&bytes[1..]).is_err());
        bytes[892..].copy_from_slice(&f32::NAN.to_le_bytes());
        assert!(voice_vector(&bytes).is_err());
        bytes.push(0);
        assert!(voice_vector(&bytes).is_err());
    }

    #[test]
    fn reject_invalid_or_oversized_pcm_before_appending() {
        let mut pcm = vec![];
        append_audio(&mut pcm, &[1, 2], &[-1., 1.]).unwrap();
        for bad in [f32::NAN, f32::INFINITY, -1.01, 1.01] {
            assert!(append_audio(&mut pcm, &[1, 1], &[bad]).is_err());
        }
        assert!(append_audio(&mut pcm, &[2, 1], &[0., 0.]).is_err());
        assert_eq!(pcm, [-1., 1.]);
        pcm.resize(MAX_SAMPLES, 0.);
        assert!(append_audio(&mut pcm, &[1, 1], &[0.]).is_err());
        assert_eq!(pcm.len(), MAX_SAMPLES);
    }

    #[test]
    fn require_assets_before_loading_code() {
        assert!(
            synthesize(&BTreeMap::new(), "hello")
                .unwrap_err()
                .contains("model")
        );
    }
}
