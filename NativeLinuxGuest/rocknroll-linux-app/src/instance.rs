use rocknroll_domain::JoinDestination;
use rocknroll_library::ensure_private_runtime_dir;
use rocknroll_mcp::verify_peer_same_uid;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use tokio::sync::mpsc;
use url::Url;

pub fn instance_socket_path() -> io::Result<PathBuf> {
    Ok(ensure_private_runtime_dir()?.join("instance.sock"))
}

/// Strictly validates an incoming `conferenceguest://join?url=...` or `https://...` invocation argument
/// (<= 4096 bytes, no ASCII control chars, HTTPS target without userinfo or fragments).
pub fn validate_cli_join_argument(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 4096 {
        return Err("Invitation URL length out of bounds".into());
    }
    if trimmed.chars().any(|c| c.is_control()) {
        return Err("Invitation URL contains control characters".into());
    }
    if trimmed.starts_with("conferenceguest://") || trimmed.starts_with("https://") {
        let parsed = Url::parse(trimmed).map_err(|e| format!("Invalid URL: {e}"))?;
        if !parsed.username().is_empty() || parsed.password().is_some() {
            return Err("Invitation URL must not embed userinfo".into());
        }
        if parsed.fragment().is_some() && parsed.scheme() == "conferenceguest" {
            return Err("Deep link must not carry fragments".into());
        }
        JoinDestination::parse(trimmed, None).map_err(|e| e.to_string())?;
        return Ok(trimmed.to_string());
    }
    Err("Unsupported URI scheme".into())
}

pub fn extract_cli_invitation() -> Option<String> {
    for arg in std::env::args().skip(1) {
        if arg.starts_with("--") {
            continue;
        }
        if let Ok(valid) = validate_cli_join_argument(&arg) {
            return Some(valid);
        }
    }
    None
}

/// Attempts to hand off an invocation (or focus ping) to an already-running Rock'n'Roll instance.
/// Returns `Ok(true)` if an existing instance accepted the handoff.
pub fn try_forward_to_running_instance(pending_url: Option<&str>) -> io::Result<bool> {
    let sock = instance_socket_path()?;
    if !sock.exists() {
        return Ok(false);
    }
    let mut stream = match UnixStream::connect(&sock) {
        Ok(s) => s,
        Err(_) => return Ok(false),
    };
    verify_peer_same_uid(&stream)?;
    let cmd = match pending_url {
        Some(url) => format!("JOIN {url}\n"),
        None => "FOCUS\n".to_string(),
    };
    stream.write_all(cmd.as_bytes())?;
    stream.flush()?;
    Ok(true)
}

pub fn start_instance_listener(tx: mpsc::UnboundedSender<Option<String>>) -> io::Result<()> {
    let sock = instance_socket_path()?;
    if sock.exists() {
        let _ = std::fs::remove_file(&sock);
    }
    let listener = UnixListener::bind(&sock)?;
    std::fs::set_permissions(&sock, std::fs::Permissions::from_mode(0o600))?;
    std::thread::spawn(move || {
        for incoming in listener.incoming() {
            let Ok(stream) = incoming else {
                break;
            };
            if verify_peer_same_uid(&stream).is_err() {
                continue;
            }
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            if reader.read_line(&mut line).is_ok() {
                let trimmed = line.trim();
                if let Some(url) = trimmed.strip_prefix("JOIN ") {
                    if let Ok(valid) = validate_cli_join_argument(url) {
                        let _ = tx.send(Some(valid));
                    }
                } else if trimmed == "FOCUS" {
                    let _ = tx.send(None);
                }
            }
        }
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_safe_deep_links_and_rejects_userinfo_or_control_chars() {
        assert!(validate_cli_join_argument("https://rock.glowsoft.ru/jams/test").is_ok());
        assert!(validate_cli_join_argument(
            "conferenceguest://join?url=https%3A%2F%2Frock.glowsoft.ru%2Fjams%2Ftest"
        )
        .is_ok());
        assert!(validate_cli_join_argument("https://user:pass@rock.glowsoft.ru/jams/test").is_err());
        assert!(validate_cli_join_argument("https://rock.glowsoft.ru/\n").is_err());
        assert!(validate_cli_join_argument("javascript:alert(1)").is_err());
    }
}
