use crate::crypto::{open_envelope, seal_envelope, EncryptedEnvelope, SyncCryptoError};
use rocknroll_library::obsidian::atomic_write;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use thiserror::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SyncZoneKind {
    Library,
    Transcripts,
    Schedule,
}

impl SyncZoneKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Library => "library",
            Self::Transcripts => "transcripts",
            Self::Schedule => "schedule",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudZoneSession {
    pub account: String,
    pub generation: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyncZoneRecord {
    pub record_name: String,
    pub updated_at_ms: i64,
    pub payload: serde_json::Value,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudZoneChanges {
    pub records: Vec<SyncZoneRecord>,
    pub deleted_record_names: Vec<String>,
    pub cursor: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WebDavConfig {
    pub endpoint_url: String,
    pub username: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct S3Config {
    pub endpoint_url: String,
    pub bucket: String,
    pub region: String,
    pub prefix: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudKitRestConfig {
    pub container_id: String,
    pub environment: String,
}

#[derive(Debug, Error)]
pub enum SyncTransportError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("Crypto error: {0}")]
    Crypto(#[from] SyncCryptoError),
    #[error("Sync conflict on record {0}")]
    Conflict(String),
}

pub trait SyncTransport {
    fn save(
        &self,
        zone: SyncZoneKind,
        session: &CloudZoneSession,
        records: &[SyncZoneRecord],
    ) -> Result<(), SyncTransportError>;

    fn fetch_changes(
        &self,
        zone: SyncZoneKind,
        session: &CloudZoneSession,
        since_cursor: Option<&str>,
    ) -> Result<CloudZoneChanges, SyncTransportError>;
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum SyncPolicyOutcome {
    DeferredDuringCall,
    Completed { uploaded: usize, downloaded: usize },
    TimedOut,
    Cancelled,
}

/// Runs E2EE folder sync with active-call deference (`f0f56275`) and a hard deadline (`29d4d137`).
pub fn run_folder_sync_bounded(
    root: &Path,
    passphrase: &str,
    zone: SyncZoneKind,
    session: &CloudZoneSession,
    outgoing: Vec<SyncZoneRecord>,
    timeout_ms: u64,
    active_call: bool,
) -> Result<SyncPolicyOutcome, SyncTransportError> {
    if active_call {
        return Ok(SyncPolicyOutcome::DeferredDuringCall);
    }

    let root_owned = root.to_path_buf();
    let pass_owned = passphrase.to_string();
    let session_owned = session.clone();
    let (tx, rx) = std::sync::mpsc::channel();

    std::thread::spawn(move || {
        let key = crate::crypto::derive_master_key(&pass_owned, b"rocknroll-folder-sync-salt");
        let transport = FolderSyncTransport::new(root_owned, key);
        let res = (|| -> Result<SyncPolicyOutcome, SyncTransportError> {
            let uploaded = outgoing.len();
            if !outgoing.is_empty() {
                transport.save(zone, &session_owned, &outgoing)?;
            }
            let fetched = transport.fetch_changes(zone, &session_owned, None)?;
            Ok(SyncPolicyOutcome::Completed {
                uploaded,
                downloaded: fetched.records.len(),
            })
        })();
        let _ = tx.send(res);
    });

    match rx.recv_timeout(std::time::Duration::from_millis(timeout_ms.max(1))) {
        Ok(res) => res,
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => Ok(SyncPolicyOutcome::TimedOut),
        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => Ok(SyncPolicyOutcome::Cancelled),
    }
}

/// Cross-platform E2EE sync transport storing encrypted envelopes inside any user-selected folder
/// (OneDrive, Syncthing, Dropbox, Nextcloud, NAS).
pub struct FolderSyncTransport {
    root: PathBuf,
    master_key: [u8; 32],
}

impl FolderSyncTransport {
    pub fn new(root: impl Into<PathBuf>, master_key: [u8; 32]) -> Self {
        Self {
            root: root.into(),
            master_key,
        }
    }

    fn zone_dir(&self, zone: SyncZoneKind) -> PathBuf {
        self.root.join(zone.as_str())
    }

    fn safe_record_filename(record_name: &str) -> String {
        record_name
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                    c
                } else {
                    '_'
                }
            })
            .collect()
    }
}

impl SyncTransport for FolderSyncTransport {
    fn save(
        &self,
        zone: SyncZoneKind,
        session: &CloudZoneSession,
        records: &[SyncZoneRecord],
    ) -> Result<(), SyncTransportError> {
        let dir = self.zone_dir(zone);
        fs::create_dir_all(&dir)?;
        for rec in records {
            let payload_bytes = serde_json::to_vec(rec)?;
            let env = seal_envelope(
                &self.master_key,
                zone.as_str(),
                &rec.record_name,
                &session.generation,
                &payload_bytes,
            )?;
            let env_bytes = serde_json::to_vec_pretty(&env)?;
            let path = dir.join(format!("{}.rnr.json", Self::safe_record_filename(&rec.record_name)));
            atomic_write(&path, &env_bytes).map_err(|e| {
                std::io::Error::new(std::io::ErrorKind::Other, e.to_string())
            })?;
        }
        Ok(())
    }

    fn fetch_changes(
        &self,
        zone: SyncZoneKind,
        _session: &CloudZoneSession,
        since_cursor: Option<&str>,
    ) -> Result<CloudZoneChanges, SyncTransportError> {
        let dir = self.zone_dir(zone);
        if !Path::new(&dir).exists() {
            return Ok(CloudZoneChanges {
                records: Vec::new(),
                deleted_record_names: Vec::new(),
                cursor: since_cursor.map(|s| s.to_string()),
            });
        }
        let since_ms: i64 = since_cursor.and_then(|s| s.parse().ok()).unwrap_or(0);
        let mut records = Vec::new();
        let mut max_ts = since_ms;
        for entry in fs::read_dir(&dir)? {
            let entry = entry?;
            let path = entry.path();
            if !path.is_file() || path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            let raw = fs::read(&path)?;
            let env: EncryptedEnvelope = serde_json::from_slice(&raw)?;
            let plain = open_envelope(&self.master_key, &env)?;
            let rec: SyncZoneRecord = serde_json::from_slice(&plain)?;
            if rec.updated_at_ms > since_ms {
                max_ts = max_ts.max(rec.updated_at_ms);
                records.push(rec);
            }
        }
        records.sort_by_key(|r| r.updated_at_ms);
        Ok(CloudZoneChanges {
            records,
            deleted_record_names: Vec::new(),
            cursor: Some(max_ts.to_string()),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::derive_master_key;
    use tempfile::tempdir;

    #[test]
    fn syncs_encrypted_records_across_replicas_via_folder_transport() {
        let dir = tempdir().unwrap();
        let key = derive_master_key("band-rehearsal-key", b"salt-0123456789");
        let replica_a = FolderSyncTransport::new(dir.path(), key);
        let replica_b = FolderSyncTransport::new(dir.path(), key);
        let session = CloudZoneSession {
            account: "shared-folder".into(),
            generation: "gen-1".into(),
        };

        replica_a
            .save(
                SyncZoneKind::Library,
                &session,
                &[SyncZoneRecord {
                    record_name: "room-test".into(),
                    updated_at_ms: 100,
                    payload: serde_json::json!({"title": "Test Jam", "starred": true}),
                }],
            )
            .unwrap();

        let changes = replica_b
            .fetch_changes(SyncZoneKind::Library, &session, None)
            .unwrap();
        assert_eq!(changes.records.len(), 1);
        assert_eq!(changes.records[0].record_name, "room-test");
        assert_eq!(changes.cursor.as_deref(), Some("100"));

        let empty_poll = replica_b
            .fetch_changes(SyncZoneKind::Library, &session, changes.cursor.as_deref())
            .unwrap();
        assert!(empty_poll.records.is_empty());
    }

    #[test]
    fn defers_sync_during_active_call_and_completes_when_idle() {
        let dir = tempdir().unwrap();
        let session = CloudZoneSession {
            account: "local".into(),
            generation: "g1".into(),
        };
        let deferred = run_folder_sync_bounded(
            dir.path(),
            "secret",
            SyncZoneKind::Library,
            &session,
            vec![],
            2_000,
            true,
        )
        .unwrap();
        assert_eq!(deferred, SyncPolicyOutcome::DeferredDuringCall);

        let completed = run_folder_sync_bounded(
            dir.path(),
            "secret",
            SyncZoneKind::Library,
            &session,
            vec![SyncZoneRecord {
                record_name: "ping".into(),
                updated_at_ms: 42,
                payload: serde_json::json!({"ok": true}),
            }],
            5_000,
            false,
        )
        .unwrap();
        assert_eq!(
            completed,
            SyncPolicyOutcome::Completed {
                uploaded: 1,
                downloaded: 1,
            }
        );
    }
}
