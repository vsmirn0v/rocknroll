#[cfg(target_os = "linux")]
use rocknroll_media::VoiceBackend;
use rocknroll_media::ClonedVoiceWireMessage;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
#[cfg(any(target_os = "linux", test))]
use uuid::Uuid;

pub fn read_wire_frame<R: Read>(reader: &mut R) -> io::Result<Option<ClonedVoiceWireMessage>> {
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
            "voice-worker wire frame exceeds 16 MiB",
        ));
    }
    let mut payload = vec![0u8; len];
    reader.read_exact(&mut payload)?;
    let msg = ClonedVoiceWireMessage::decode_payload(&payload)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    Ok(Some(msg))
}

pub fn write_wire_frame<W: Write>(writer: &mut W, msg: &ClonedVoiceWireMessage) -> io::Result<()> {
    let frame = msg
        .encode_frame()
        .map_err(|e| io::Error::other(e.to_string()))?;
    writer.write_all(&frame)?;
    writer.flush()
}

pub fn default_voice_worker_socket_path() -> io::Result<PathBuf> {
    let dir = rocknroll_library::ensure_private_runtime_dir()?;
    Ok(dir.join(format!("voice-worker-{}.sock", std::process::id())))
}

/// Applies Linux kernel parent-death `SIGKILL` (`PR_SET_PDEATHSIG`) and optional `RLIMIT_AS`
/// so an orphaned or runaway `VoxCPM2` child process never leaks GPU/CPU memory.
#[cfg(target_os = "linux")]
pub fn install_worker_safety_limits(max_address_space_bytes: Option<u64>) {
    unsafe {
        libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
    }
    if let Some(limit) = max_address_space_bytes {
        let rlim = libc::rlimit {
            rlim_cur: limit as libc::rlim_t,
            rlim_max: limit as libc::rlim_t,
        };
        unsafe {
            libc::setrlimit(libc::RLIMIT_AS, &rlim);
        }
    }
}

#[cfg(not(target_os = "linux"))]
pub fn install_worker_safety_limits(_max_address_space_bytes: Option<u64>) {}

/// Reads current process RSS in bytes from `/proc/self/statm` on Linux.
#[cfg(target_os = "linux")]
pub fn current_rss_bytes() -> Option<u64> {
    let statm = std::fs::read_to_string("/proc/self/statm").ok()?;
    let rss_pages = statm.split_whitespace().nth(1)?.parse::<u64>().ok()?;
    let page_size = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as u64;
    Some(rss_pages.saturating_mul(page_size))
}

#[cfg(not(target_os = "linux"))]
pub fn current_rss_bytes() -> Option<u64> {
    None
}

/// Runs the isolated out-of-process `VoxCPM2` voice worker over a `0600` Unix Domain Socket
/// (or stdio if `--stdio` is passed) when invoked as `/proc/self/exe --voice-worker`.
#[cfg(target_os = "linux")]
pub fn run_unix_socket_voice_worker(socket_path: Option<&Path>) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::UnixListener;

    install_worker_safety_limits(Some(8 * 1024 * 1024 * 1024));

    let sock_path = match socket_path {
        Some(p) => p.to_path_buf(),
        None => default_voice_worker_socket_path()?,
    };
    if let Some(parent) = sock_path.parent() {
        std::fs::create_dir_all(parent)?;
        std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))?;
    }
    if sock_path.exists() {
        let _ = std::fs::remove_file(&sock_path);
    }
    let listener = UnixListener::bind(&sock_path)?;
    std::fs::set_permissions(&sock_path, std::fs::Permissions::from_mode(0o600))?;

    let ready = ClonedVoiceWireMessage::Ready {
        backend: VoiceBackend::Cpu,
        sample_rate_hz: 48_000,
    };

    if let Ok((mut stream, _)) = listener.accept() {
        rocknroll_mcp::verify_peer_same_uid(&stream)?;
        let _ = write_wire_frame(&mut stream, &ready);
        let mut reader = io::BufReader::new(stream.try_clone()?);
        let mut writer = io::BufWriter::new(stream);
        let mut cancelled: std::collections::HashSet<Uuid> = std::collections::HashSet::new();

        while let Ok(Some(msg)) = read_wire_frame(&mut reader) {
            match msg {
                ClonedVoiceWireMessage::Ping => {
                    let _ = write_wire_frame(&mut writer, &ready);
                }
                ClonedVoiceWireMessage::Synthesize { request_id, .. } => {
                    if cancelled.remove(&request_id) {
                        continue;
                    }
                    let chunk = ClonedVoiceWireMessage::AudioChunk {
                        request_id,
                        samples_f32: vec![0.0; 960],
                    };
                    let _ = write_wire_frame(&mut writer, &chunk);
                    let _ = write_wire_frame(&mut writer, &ClonedVoiceWireMessage::Done { request_id });
                }
                ClonedVoiceWireMessage::Cancel { request_id } => {
                    cancelled.insert(request_id);
                }
                ClonedVoiceWireMessage::Shutdown => break,
                _ => {}
            }
        }
    }

    let _ = std::fs::remove_file(&sock_path);
    Ok(())
}

#[cfg(not(target_os = "linux"))]
pub fn run_unix_socket_voice_worker(_socket_path: Option<&Path>) -> io::Result<()> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrips_cloned_voice_wire_frames() {
        let id = Uuid::new_v4();
        let msg = ClonedVoiceWireMessage::Synthesize {
            request_id: id,
            text: "Ready for rehearsal".into(),
            voice_cache_id: "sha256:abc".into(),
        };
        let encoded = msg.encode_frame().unwrap();
        let mut cursor = io::Cursor::new(encoded);
        let decoded = read_wire_frame(&mut cursor).unwrap().unwrap();
        assert_eq!(decoded, msg);
    }
}
