//! Guard the exact protobuf passed to ONNX Runtime. A model loaded from bytes
//! can still reference external tensors relative to the process working directory.
//! Schema: https://github.com/onnx/onnx/blob/v1.21.0/onnx/onnx.proto3
use super::Result;

const BAD: &str = "Expected a self-contained Chotu ONNX protobuf";
const EXTERNAL: &str = "Chotu external tensor files are not supported";

#[derive(Clone, Copy, PartialEq)]
enum Message {
    Model,
    Training,
    Function,
    Graph,
    Node,
    Attribute,
    Sparse,
    Tensor,
}

fn varint(bytes: &mut &[u8]) -> Result<u64> {
    let mut value = 0;
    for shift in (0..=63).step_by(7) {
        let (&b, rest) = bytes.split_first().ok_or(BAD)?;
        *bytes = rest;
        // Reject overflowing and non-minimal encodings, including tags that
        // could truncate to a different field in a 32-bit protobuf parser.
        if (shift == 63 && b > 1) || (shift > 0 && b == 0) {
            return Err(BAD.into());
        }
        value |= u64::from(b & 0x7f) << shift;
        if b < 128 {
            return Ok(value);
        }
    }
    Err(BAD.into())
}

// Only descend into fields whose schema can contain tensors. Raw tensor data,
// strings and typed scalar arrays stay opaque. Fail closed on unknown fields
// in these enclosing messages so schema changes require explicit review.
fn inspect(kind: Message, mut bytes: &[u8], depth: u8) -> Result<()> {
    use Message::*;
    if depth == 0 {
        return Err(BAD.into());
    }
    let mut version = false;
    let mut graph = false;
    while !bytes.is_empty() {
        let tag = varint(&mut bytes)?;
        let wire = tag & 7;
        let mut scalar = 0;
        let len = match wire {
            0 => {
                scalar = varint(&mut bytes)?;
                0
            }
            1 => 8,
            2 => usize::try_from(varint(&mut bytes)?).map_err(|_| BAD)?,
            5 => 4,
            _ => return Err(BAD.into()),
        };
        let (body, rest) = bytes.split_at_checked(len).ok_or(BAD)?;
        bytes = rest;
        let child = match (kind, tag >> 3, wire) {
            (Model, 1, 0) if !version && (1..=13).contains(&scalar) => {
                version = true;
                continue;
            }
            (Model, 7, 2) if !graph && !body.is_empty() => {
                graph = true;
                Graph
            }
            (Model, 20, 2) => Training,
            (Model, 25, 2) => Function,
            (Training, 1 | 2, 2) => Graph,
            (Function, 7, 2) | (Graph, 1, 2) => Node,
            (Function, 11, 2) | (Node, 5, 2) => Attribute,
            (Graph, 5, 2) | (Attribute, 5 | 10, 2) | (Sparse, 1 | 2, 2) => Tensor,
            (Graph, 15, 2) | (Attribute, 22 | 23, 2) => Sparse,
            (Attribute, 6 | 11, 2) => Graph,
            (Tensor, 13, _) => return Err(EXTERNAL.into()),
            (Tensor, 14, 0) => {
                if scalar != 0 {
                    return Err(EXTERNAL.into());
                }
                continue;
            }
            (Model, 2..=4 | 6 | 8 | 14 | 26, 2)
            | (Model, 5, 0)
            | (Training, 3 | 4, 2)
            | (Function, 1 | 4..=6 | 8..=10 | 12..=14, 2)
            | (Graph, 2 | 10..=14 | 16, 2)
            | (Node, 1..=4 | 6..=10, 2)
            | (Attribute, 1 | 4 | 9 | 13..=15 | 21, 2)
            | (Attribute, 2, 5)
            | (Attribute, 3 | 20, 0)
            | (Attribute, 7, 2 | 5)
            | (Attribute, 8, 0 | 2)
            | (Sparse, 3, 0 | 2)
            | (Tensor, 1 | 5 | 7 | 11, 0 | 2)
            | (Tensor, 2, 0)
            | (Tensor, 3 | 6 | 8 | 9 | 12 | 16, 2)
            | (Tensor, 4, 2 | 5)
            | (Tensor, 10, 1 | 2) => continue,
            _ => return Err(BAD.into()),
        };
        inspect(child, body, depth - 1)?;
    }
    if kind == Model && !(version && graph) {
        return Err(BAD.into());
    }
    Ok(())
}

pub(super) fn self_contained(bytes: &[u8]) -> Result<()> {
    if bytes.len() > i32::MAX as usize || bytes.get(4..8) == Some(b"ORTM") {
        return Err(BAD.into());
    }
    inspect(Message::Model, bytes, 48)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Wrap a payload in length-delimited fields from the innermost outwards.
    fn nested(path: &[u8], payload: &[u8]) -> Vec<u8> {
        let mut data = payload.to_vec();
        for &field in path.iter().rev() {
            let mut header = vec![];
            for mut n in [usize::from(field) * 8 + 2, data.len()] {
                while n >= 128 {
                    header.push((n as u8) | 128);
                    n >>= 7;
                }
                header.push(n as u8);
            }
            header.append(&mut data);
            data = header;
        }
        data
    }

    fn model(path: &[u8], payload: &[u8]) -> Vec<u8> {
        let mut data = vec![8, 8]; // ONNX IR version 8
        if path[0] != 7 {
            data.extend(nested(&[7, 2], b"graph"));
        }
        data.extend(nested(path, payload));
        data
    }

    #[test]
    fn block_existing_unlisted_sidecar_before_runtime_setup() {
        use std::{fs, io::Write};
        // Cargo reuses a PID after a test binary exits, so the name may still
        // exist from an earlier run. Retry until the create wins.
        // Cargo reuses a PID after a test binary exits, so the name may still
        // exist from an earlier run. Retry until the create wins.
        let name = loop {
            let name = format!(
                "pz-chotu-sidecar-{}-{}.bin",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            );
            match fs::File::create_new(&name) {
                Ok(mut file) => {
                    file.write_all(&1_f32.to_le_bytes()).unwrap();
                    drop(file);
                    break name;
                }
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                    std::thread::sleep(std::time::Duration::from_millis(10));
                    continue;
                }
                Err(e) => panic!("cannot create voice test sidecar: {e}"),
            }
        };
        let mut entry = nested(&[1], b"location");
        entry.extend(nested(&[2], name.as_bytes()));
        let mut tensor = vec![8, 1, 16, 1, 66, 1, b'w', 112, 1];
        tensor.extend(nested(&[13], &entry));
        let graph = model(&[7, 5], &tensor);
        let assets = [
            ("model".into(), graph),
            ("voice".into(), vec![0; 896]),
            ("vocab".into(), br#"{"h":50}"#.to_vec()),
            ("lexicon".into(), br#"{"hello":"h"}"#.to_vec()),
        ]
        .into();
        let result = super::super::synthesize(&assets, "hello");
        fs::remove_file(&name).unwrap();
        assert_eq!(result.unwrap_err(), EXTERNAL);
    }

    #[test]
    fn inspect_all_tensor_locations_but_leave_inline_data_opaque() {
        let paths: &[&[u8]] = &[
            &[7, 5],
            &[7, 15, 1],
            &[7, 15, 2],
            &[7, 1, 5, 5],
            &[7, 1, 5, 10],
            &[7, 1, 5, 6, 5],
            &[7, 1, 5, 11, 5],
            &[7, 1, 5, 22, 1],
            &[7, 1, 5, 23, 2],
            &[20, 1, 5],
            &[20, 2, 5],
            &[25, 7, 5, 5],
            &[25, 11, 10],
        ];
        for path in paths {
            // A raw tensor may legitimately contain these bytes.
            self_contained(&model(path, &[112, 0, 74, 4, 106, 0, 112, 1])).unwrap();
            for data in [[106, 0], [112, 1], [112, 2]] {
                assert_eq!(self_contained(&model(path, &data)).unwrap_err(), EXTERNAL);
            }
        }
    }

    #[test]
    fn reject_malformed_envelopes_and_alternate_formats() {
        for data in [
            &[][..],
            &[8, 8],
            &[8, 8, 58, 2, 0],
            &[8, 8, 58, 1, 11],
            &[8, 8, 58, 4, b'O', b'R', b'T', b'M'],
            &[0x88, 0, 8, 58, 2, 18, 0],
            &[255; 11],
        ] {
            assert_eq!(self_contained(data).unwrap_err(), BAD);
        }
        assert!(self_contained(&model(&[7, 5], &[106, 255, 255])).is_err());
        let mut path = vec![7];
        path.extend([1, 5, 6].repeat(20));
        path.push(5);
        assert_eq!(self_contained(&model(&path, &[16, 1])).unwrap_err(), BAD);
    }
}
