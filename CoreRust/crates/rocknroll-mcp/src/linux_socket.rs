#[cfg(target_os = "linux")]
use crate::server::McpServer;
#[cfg(target_os = "linux")]
use std::io::{self, BufRead, BufReader, Write};
#[cfg(target_os = "linux")]
use std::os::unix::fs::PermissionsExt;
#[cfg(target_os = "linux")]
use std::os::unix::io::AsRawFd;
#[cfg(target_os = "linux")]
use std::os::unix::net::{UnixListener, UnixStream};
#[cfg(target_os = "linux")]
use std::path::{Path, PathBuf};
#[cfg(target_os = "linux")]
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(target_os = "linux")]
use std::sync::{Arc, Mutex};
#[cfg(target_os = "linux")]
use std::thread;

#[cfg(target_os = "linux")]
pub fn default_mcp_socket_path() -> io::Result<PathBuf> {
    Ok(rocknroll_library::ensure_private_runtime_dir()?.join("mcp.sock"))
}

#[cfg(target_os = "linux")]
pub fn verify_peer_same_uid(stream: &UnixStream) -> io::Result<()> {
    let fd = stream.as_raw_fd();
    let mut ucred = libc::ucred {
        pid: 0,
        uid: u32::MAX,
        gid: u32::MAX,
    };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut ucred as *mut libc::ucred).cast(),
            &mut len,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    let expected_uid = unsafe { libc::geteuid() };
    if ucred.uid != expected_uid {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "MCP socket peer UID {} does not match host UID {}",
                ucred.uid, expected_uid
            ),
        ));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub struct LinuxMcpSocketServer {
    socket_path: PathBuf,
    stop: Arc<AtomicBool>,
    join_handle: Option<thread::JoinHandle<()>>,
}

#[cfg(target_os = "linux")]
impl LinuxMcpSocketServer {
    pub fn start(
        socket_path: PathBuf,
        handler: Arc<Mutex<McpServer>>,
    ) -> io::Result<Self> {
        if let Some(parent) = socket_path.parent() {
            std::fs::create_dir_all(parent)?;
            std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))?;
        }
        if socket_path.exists() {
            let _ = std::fs::remove_file(&socket_path);
        }
        let listener = UnixListener::bind(&socket_path)?;
        std::fs::set_permissions(&socket_path, std::fs::Permissions::from_mode(0o600))?;
        listener.set_nonblocking(true)?;

        let stop = Arc::new(AtomicBool::new(false));
        let stop_flag = Arc::clone(&stop);
        let join_handle = thread::spawn(move || {
            while !stop_flag.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        if verify_peer_same_uid(&stream).is_err() {
                            continue;
                        }
                        let _ = stream.set_nonblocking(false);
                        let srv = Arc::clone(&handler);
                        thread::spawn(move || handle_socket_client(stream, srv));
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(std::time::Duration::from_millis(25));
                    }
                    Err(_) => break,
                }
            }
        });

        Ok(Self {
            socket_path,
            stop,
            join_handle: Some(join_handle),
        })
    }

    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }
}

#[cfg(target_os = "linux")]
impl Drop for LinuxMcpSocketServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(h) = self.join_handle.take() {
            let _ = h.join();
        }
        let _ = std::fs::remove_file(&self.socket_path);
    }
}

#[cfg(target_os = "linux")]
fn handle_socket_client(stream: UnixStream, server: Arc<Mutex<McpServer>>) {
    let Ok(writer_stream) = stream.try_clone() else {
        return;
    };
    let reader = BufReader::new(stream);
    let mut writer = io::BufWriter::new(writer_stream);

    for line in reader.lines() {
        let Ok(raw) = line else {
            break;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let reply = {
            let mut guard = server.lock().unwrap();
            guard.handle_json_rpc(trimmed)
        };
        if let Some(resp) = reply {
            if writeln!(writer, "{resp}").is_err() || writer.flush().is_err() {
                break;
            }
        }
    }
}

#[cfg(target_os = "linux")]
pub fn try_proxy_stdio_to_socket(socket_path: &Path) -> io::Result<bool> {
    if !socket_path.exists() {
        return Ok(false);
    }
    let stream = match UnixStream::connect(socket_path) {
        Ok(s) => s,
        Err(_) => return Ok(false),
    };
    verify_peer_same_uid(&stream)?;

    let read_stream = stream.try_clone()?;
    let mut write_stream = io::BufWriter::new(stream);

    let reader_thread = thread::spawn(move || {
        let stdout = io::stdout();
        let mut out = io::BufWriter::new(stdout.lock());
        let sock_reader = BufReader::new(read_stream);
        for line in sock_reader.lines() {
            let Ok(resp) = line else {
                break;
            };
            if writeln!(out, "{resp}").is_err() || out.flush().is_err() {
                break;
            }
        }
    });

    let stdin = io::stdin();
    for line in stdin.lock().lines() {
        let Ok(raw) = line else {
            break;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if writeln!(write_stream, "{trimmed}").is_err() || write_stream.flush().is_err() {
            break;
        }
    }
    drop(write_stream);
    let _ = reader_thread.join();
    Ok(true)
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use rocknroll_library::MeetingLibraryStore;
    use crate::contracts::McpProfile;

    #[test]
    fn unix_socket_server_enforces_0600_and_serves_native_tools() {
        let tmp = tempfile::tempdir().unwrap();
        let sock = tmp.path().join("mcp.sock");
        let store = MeetingLibraryStore::open_in_memory().unwrap();
        let srv = Arc::new(Mutex::new(McpServer::new(McpProfile::Native, store)));
        let _server = LinuxMcpSocketServer::start(sock.clone(), srv).unwrap();

        let mode = std::fs::metadata(&sock).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        let stream = UnixStream::connect(&sock).unwrap();
        verify_peer_same_uid(&stream).unwrap();
        let mut writer = stream.try_clone().unwrap();
        let mut reader = BufReader::new(stream);

        writeln!(
            writer,
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"rocknroll_status\",\"arguments\":{{}}}}}}"
        )
        .unwrap();
        writer.flush().unwrap();

        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(parsed["result"]["isError"], false);
        let text = parsed["result"]["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("\"native\""));
    }
}
