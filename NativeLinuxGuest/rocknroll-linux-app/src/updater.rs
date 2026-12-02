use rocknroll_linux_platform::ed25519::verify_pinned_ed25519_hex;
use rocknroll_providers::tls::build_http_client;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UpdateChannel {
    Stable,
    Beta,
}

impl UpdateChannel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Stable => "stable",
            Self::Beta => "beta",
        }
    }

    pub fn feed_url(self) -> String {
        let arch = if cfg!(target_arch = "aarch64") {
            "linux-arm64"
        } else {
            "linux-x64"
        };
        format!(
            "https://rock.glowsoft.ru/linux/{}/releases.{}.json",
            self.as_str(),
            arch
        )
    }

    pub fn velopack_channel_name(self) -> String {
        let arch = if cfg!(target_arch = "aarch64") {
            "linux-arm64"
        } else {
            "linux-x64"
        };
        format!("{}-{arch}", self.as_str())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignedUpdateTarget {
    pub version: String,
    pub build: String,
    #[serde(rename = "downloadURL")]
    pub download_url: String,
    pub sha256: String,
    #[serde(rename = "ed25519Signature", default)]
    pub ed25519_signature: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignedLinuxInventory {
    #[serde(rename = "schemaVersion")]
    pub schema_version: u32,
    pub channel: String,
    pub targets: std::collections::BTreeMap<String, SignedUpdateTarget>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateCheckReport {
    pub channel: String,
    pub feed_url: String,
    pub latest_sha256: String,
    pub target_version: Option<String>,
    pub velopack_available: Option<String>,
}

pub fn current_linux_rid() -> &'static str {
    if cfg!(target_arch = "aarch64") {
        "linux-arm64"
    } else {
        "linux-x64"
    }
}

pub fn verify_signed_latest_inventory(
    raw_json: &[u8],
    sig_hex: &str,
) -> Result<SignedLinuxInventory, String> {
    verify_pinned_ed25519_hex(raw_json, sig_hex).map_err(|e| e.to_string())?;
    let inv: SignedLinuxInventory =
        serde_json::from_slice(raw_json).map_err(|e| format!("Invalid update JSON: {e}"))?;
    if inv.schema_version != 1 {
        return Err("Unsupported update inventory schemaVersion".into());
    }
    Ok(inv)
}

pub async fn fetch_and_verify_signed_inventory(
    channel: UpdateChannel,
) -> Result<(SignedLinuxInventory, String), String> {
    let base = format!("https://rock.glowsoft.ru/linux/{}", channel.as_str());
    let client = build_http_client(Duration::from_secs(15))
        .map_err(|e| format!("HTTP client error: {e}"))?;
    let json_bytes = client
        .get(format!("{base}/latest.json"))
        .header("Cache-Control", "no-cache")
        .send()
        .await
        .map_err(|e| format!("Failed to fetch latest.json: {e}"))?
        .error_for_status()
        .map_err(|e| format!("latest.json status error: {e}"))?
        .bytes()
        .await
        .map_err(|e| format!("latest.json read failed: {e}"))?;
    let sig_text = client
        .get(format!("{base}/latest.json.sig"))
        .header("Cache-Control", "no-cache")
        .send()
        .await
        .map_err(|e| format!("Failed to fetch latest.json.sig: {e}"))?
        .error_for_status()
        .map_err(|e| format!("latest.json.sig status error: {e}"))?
        .text()
        .await
        .map_err(|e| format!("latest.json.sig read failed: {e}"))?;
    let inv = verify_signed_latest_inventory(&json_bytes, sig_text.trim())?;
    Ok((inv, sha256_bytes_hex(&json_bytes)))
}

pub fn check_for_update_with_velopack(channel: UpdateChannel) -> Result<Option<String>, String> {
    let url = format!("https://rock.glowsoft.ru/linux/{}", channel.as_str());
    let source = velopack::sources::HttpSource::new(&url);
    let opts = velopack::UpdateOptions {
        ExplicitChannel: Some(channel.velopack_channel_name()),
        ..Default::default()
    };
    let manager = velopack::UpdateManager::new(source, Some(opts), None)
        .map_err(|e| format!("Velopack init failed: {e}"))?;
    match manager.check_for_updates() {
        Ok(velopack::UpdateCheck::UpdateAvailable(info)) => {
            Ok(Some(info.TargetFullRelease.Version))
        }
        Ok(velopack::UpdateCheck::RemoteIsEmpty) | Ok(velopack::UpdateCheck::NoUpdateAvailable) => {
            Ok(None)
        }
        Err(e) => Err(format!("Update check failed: {e}")),
    }
}

pub async fn check_updates_combined(channel: UpdateChannel) -> Result<UpdateCheckReport, String> {
    let (inv, latest_sha256) = fetch_and_verify_signed_inventory(channel).await?;
    let rid = current_linux_rid();
    let target_version = inv.targets.get(rid).map(|t| t.version.clone());
    let velopack_available = tokio::task::spawn_blocking(move || check_for_update_with_velopack(channel))
        .await
        .ok()
        .and_then(|r| r.ok())
        .flatten();
    Ok(UpdateCheckReport {
        channel: channel.as_str().to_string(),
        feed_url: channel.feed_url(),
        latest_sha256,
        target_version,
        velopack_available,
    })
}

pub fn sha256_bytes_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_invalid_signed_update_inventory_and_formats_feeds() {
        assert!(UpdateChannel::Stable.feed_url().contains("https://rock.glowsoft.ru/linux/stable/releases."));
        assert_eq!(
            sha256_bytes_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        let err = verify_signed_latest_inventory(br#"{"schemaVersion":1,"channel":"stable","targets":{}}"#, "00".repeat(64).as_str());
        assert!(err.is_err());
    }
}
