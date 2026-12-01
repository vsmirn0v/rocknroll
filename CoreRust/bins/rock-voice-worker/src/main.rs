use rocknroll_media::{ClonedVoiceWireMessage, VoiceBackend};
use std::io::{self, Read, Write};

fn read_frame<R: Read>(reader: &mut R) -> io::Result<Option<ClonedVoiceWireMessage>> {
    let mut len_buf = [0u8; 4];
    match reader.read_exact(&mut len_buf) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > 16 * 1024 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "wire frame exceeds 16 MiB limit",
        ));
    }
    let mut payload = vec![0u8; len];
    reader.read_exact(&mut payload)?;
    let msg = ClonedVoiceWireMessage::decode_payload(&payload)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    Ok(Some(msg))
}

fn write_frame<W: Write>(writer: &mut W, msg: &ClonedVoiceWireMessage) -> io::Result<()> {
    let frame = msg
        .encode_frame()
        .map_err(|e| io::Error::new(io::ErrorKind::Other, e.to_string()))?;
    writer.write_all(&frame)?;
    writer.flush()
}

fn main() {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = io::BufReader::new(stdin.lock());
    let mut writer = io::BufWriter::new(stdout.lock());

    let ready = ClonedVoiceWireMessage::Ready {
        backend: VoiceBackend::Cpu,
        sample_rate_hz: 48_000,
    };
    if write_frame(&mut writer, &ready).is_err() {
        return;
    }

    while let Ok(Some(msg)) = read_frame(&mut reader) {
        match msg {
            ClonedVoiceWireMessage::Ping => {
                let _ = write_frame(&mut writer, &ready);
            }
            ClonedVoiceWireMessage::Synthesize { request_id, .. } => {
                // Emits 48 kHz mono silence frame stub until ONNX Runtime VoxCPM2 weights are attached.
                let chunk = ClonedVoiceWireMessage::AudioChunk {
                    request_id,
                    samples_f32: vec![0.0; 960],
                };
                let _ = write_frame(&mut writer, &chunk);
                let _ = write_frame(&mut writer, &ClonedVoiceWireMessage::Done { request_id });
            }
            ClonedVoiceWireMessage::Cancel { .. } => {}
            ClonedVoiceWireMessage::Shutdown => break,
            _ => {}
        }
    }
}
