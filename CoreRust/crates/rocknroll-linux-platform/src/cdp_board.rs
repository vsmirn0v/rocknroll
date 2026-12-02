use crate::ed25519::{verify_sha256_and_signature, SignatureVerifyError};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use thiserror::Error;

const CHROMIUM_BINARIES: &[&str] = &[
    "google-chrome",
    "google-chrome-stable",
    "chromium",
    "chromium-browser",
    "brave-browser",
    "microsoft-edge",
];

#[derive(Debug, Error)]
pub enum CdpBoardError {
    #[error("No host Chromium-family browser or downloaded headless runtime is installed")]
    BrowserUnavailable,
    #[error("Invalid board URL: {0}")]
    InvalidUrl(String),
    #[error("Runtime signature verification failed: {0}")]
    Signature(#[from] SignatureVerifyError),
    #[error("Browser launch error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChromiumLaunchPlan {
    pub executable: PathBuf,
    pub profile_dir: PathBuf,
    pub args: Vec<String>,
    pub uses_pipe_ipc: bool,
    pub is_downloaded_headless_pack: bool,
}

pub fn downloaded_headless_browser_path(data_dir: &Path) -> PathBuf {
    data_dir
        .join("runtimes")
        .join("browser")
        .join("chrome-headless-shell")
}

pub fn find_installed_chromium(data_dir: &Path) -> Option<(PathBuf, bool)> {
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            for name in CHROMIUM_BINARIES {
                let candidate = dir.join(name);
                if candidate.is_file() {
                    return Some((candidate, false));
                }
            }
        }
    }
    let dl = downloaded_headless_browser_path(data_dir);
    if dl.is_file() {
        return Some((dl, true));
    }
    None
}

/// Builds an isolated `--remote-debugging-pipe` Chromium launch plan (zero open TCP debug ports).
pub fn build_cdp_launch_plan(
    data_dir: &Path,
    initial_url: &str,
) -> Result<ChromiumLaunchPlan, CdpBoardError> {
    if !initial_url.starts_with("https://") && !initial_url.starts_with("http://127.0.0.1") {
        return Err(CdpBoardError::InvalidUrl(initial_url.to_string()));
    }
    let (executable, is_downloaded_headless_pack) =
        find_installed_chromium(data_dir).ok_or(CdpBoardError::BrowserUnavailable)?;
    let profile_dir = data_dir.join("BoardProfile");
    let args = vec![
        "--remote-debugging-pipe".to_string(),
        format!("--user-data-dir={}", profile_dir.display()),
        "--no-first-run".to_string(),
        "--no-default-browser-check".to_string(),
        "--disable-background-networking".to_string(),
        "--disable-sync".to_string(),
        "--headless=new".to_string(),
        "--window-size=1280,800".to_string(),
        initial_url.to_string(),
    ];
    Ok(ChromiumLaunchPlan {
        executable,
        profile_dir,
        args,
        uses_pipe_ipc: true,
        is_downloaded_headless_pack,
    })
}

/// Encodes a CDP JSON-RPC command terminated by `\0` as required by `--remote-debugging-pipe` FD 3/4.
pub fn encode_cdp_pipe_frame(id: u64, method: &str, params: serde_json::Value) -> Vec<u8> {
    let mut bytes = serde_json::json!({
        "id": id,
        "method": method,
        "params": params,
    })
    .to_string()
    .into_bytes();
    bytes.push(0);
    bytes
}

/// Verifies an optional `chromium-headless-shell` download pack against the pinned Ed25519 key.
pub fn verify_headless_browser_pack(
    archive_bytes: &[u8],
    expected_sha256_hex: &str,
    manifest_bytes: &[u8],
    manifest_sig_hex: &str,
) -> Result<(), CdpBoardError> {
    verify_sha256_and_signature(
        archive_bytes,
        expected_sha256_hex,
        manifest_bytes,
        manifest_sig_hex,
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn builds_pipe_isolated_cdp_plan_and_null_terminated_frames() {
        let dir = tempdir().unwrap();
        let dl = downloaded_headless_browser_path(dir.path());
        std::fs::create_dir_all(dl.parent().unwrap()).unwrap();
        std::fs::write(&dl, b"stub").unwrap();

        let plan = build_cdp_launch_plan(dir.path(), "https://jira.example.com/board").unwrap();
        assert!(plan.uses_pipe_ipc);
        assert!(plan.args.contains(&"--remote-debugging-pipe".to_string()));
        assert!(!plan.args.iter().any(|a| a.starts_with("--remote-debugging-port")));

        let frame = encode_cdp_pipe_frame(1, "Page.captureScreenshot", serde_json::json!({"format":"jpeg"}));
        assert_eq!(frame.last().copied(), Some(0));
    }
}
