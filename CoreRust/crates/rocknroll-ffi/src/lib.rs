use chrono::Utc;
use rocknroll_domain::{
    compute_viewport_subscriptions, decode_invitation_password, JoinDestination, MeetingEngineKind,
    MeetingInputPolicy, NoteThreeWayMerger, RosterOrderCache, RosterParticipantInput, SyncVersion,
};
use rocknroll_library::{folded, MeetingLibraryStore, MeetingSessionRecord};
use rocknroll_media::ApplicationCaptureGate;
#[cfg(feature = "livekit-webrtc")]
use rocknroll_providers::{JamService, LiveKitRockSession};
use rocknroll_providers::{ReconnectKind, UniversalMeetingEngine};
use rocknroll_sync::{
    run_folder_sync_bounded, CloudZoneSession, SyncPolicyOutcome, SyncZoneKind,
};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use thiserror::Error;
use uuid::Uuid;

uniffi::setup_scaffolding!();

#[uniffi::export]
pub fn is_livekit_webrtc_enabled() -> bool {
    rocknroll_media::is_livekit_webrtc_enabled()
}

#[derive(Debug, Error, uniffi::Error)]
pub enum CoreFfiError {
    #[error("{message}")]
    InvalidInput { message: String },
    #[error("{message}")]
    Storage { message: String },
    #[error("{message}")]
    Session { message: String },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiEngineKind {
    Guest,
    Community,
    Telemost,
    Trueconf,
}

impl From<MeetingEngineKind> for FfiEngineKind {
    fn from(value: MeetingEngineKind) -> Self {
        match value {
            MeetingEngineKind::Guest => Self::Guest,
            MeetingEngineKind::Community => Self::Community,
            MeetingEngineKind::Telemost => Self::Telemost,
            MeetingEngineKind::Trueconf => Self::Trueconf,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiJoinDestination {
    pub engine: FfiEngineKind,
    pub invitation_url: String,
    pub room_id: String,
    pub display_name_max_scalars: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiNoteMergeResult {
    pub markdown: String,
    pub had_conflict: bool,
    pub archived_loser: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSearchHit {
    pub id: String,
    pub session_id: String,
    pub title: String,
    pub snippet: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiHistorySummary {
    pub session_id: String,
    pub title: String,
    pub invitation: Option<String>,
    pub started_at: i64,
    pub ended_at: Option<i64>,
    pub state: String,
    pub note_preview: String,
    pub note_revision: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiParticipantInput {
    pub id: String,
    pub name: String,
    pub is_local: bool,
    pub speaking: bool,
    pub has_video: bool,
    pub is_sharing: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiViewportPlan {
    pub subscribed_camera_ids: Vec<String>,
    pub subscribed_share_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSyncOutcome {
    pub status: String,
    pub uploaded: u32,
    pub downloaded: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVideoFrame {
    pub sequence: u64,
    pub participant_id: String,
    pub is_screen_share: bool,
    pub width: u32,
    pub height: u32,
    pub y_stride: u32,
    pub u_stride: u32,
    pub v_stride: u32,
    pub y: Vec<u8>,
    pub u: Vec<u8>,
    pub v: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiLiveParticipant {
    pub id: String,
    pub name: String,
    pub speaking: bool,
    pub has_video: bool,
    pub is_sharing: bool,
}

#[uniffi::export]
pub fn run_folder_sync_once(
    root_dir: String,
    passphrase: String,
    active_call: bool,
    timeout_ms: u32,
) -> Result<FfiSyncOutcome, CoreFfiError> {
    let session = CloudZoneSession {
        account: "windows-local".into(),
        generation: "v1".into(),
    };
    let outcome = run_folder_sync_bounded(
        Path::new(&root_dir),
        &passphrase,
        SyncZoneKind::Library,
        &session,
        Vec::new(),
        u64::from(timeout_ms),
        active_call,
    )
    .map_err(|e| CoreFfiError::Storage {
        message: e.to_string(),
    })?;

    Ok(match outcome {
        SyncPolicyOutcome::DeferredDuringCall => FfiSyncOutcome {
            status: "deferred_during_call".into(),
            uploaded: 0,
            downloaded: 0,
        },
        SyncPolicyOutcome::Completed {
            uploaded,
            downloaded,
        } => FfiSyncOutcome {
            status: "completed".into(),
            uploaded: uploaded as u32,
            downloaded: downloaded as u32,
        },
        SyncPolicyOutcome::TimedOut => FfiSyncOutcome {
            status: "timed_out".into(),
            uploaded: 0,
            downloaded: 0,
        },
        SyncPolicyOutcome::Cancelled => FfiSyncOutcome {
            status: "cancelled".into(),
            uploaded: 0,
            downloaded: 0,
        },
    })
}

#[uniffi::export]
pub fn parse_join_destination(
    raw_url: String,
    join_link_host: Option<String>,
) -> Result<FfiJoinDestination, CoreFfiError> {
    let dest = JoinDestination::parse(&raw_url, join_link_host.as_deref())
        .map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
    let engine = dest.engine_kind();
    let policy = MeetingInputPolicy::for_engine(engine);
    Ok(FfiJoinDestination {
        engine: engine.into(),
        invitation_url: dest.invitation_url().to_string(),
        room_id: dest.room_identifier().to_string(),
        display_name_max_scalars: policy.maximum_name_scalars as u32,
    })
}

#[uniffi::export]
pub fn decode_guest_password(encoded_psw: String) -> Result<String, CoreFfiError> {
    decode_invitation_password(&encoded_psw).map_err(|e| CoreFfiError::InvalidInput {
        message: e.to_string(),
    })
}

#[uniffi::export]
pub fn fold_search_text(text: String) -> String {
    folded(&text)
}

#[uniffi::export]
pub fn merge_note_three_way(
    base_markdown: Option<String>,
    local_markdown: String,
    local_lamport: u64,
    local_device_id: String,
    remote_markdown: String,
    remote_lamport: u64,
    remote_device_id: String,
) -> FfiNoteMergeResult {
    let local_ver = SyncVersion {
        lamport: local_lamport,
        updated_at_ms: local_lamport as i64 * 1000,
        device_id: local_device_id,
    };
    let remote_ver = SyncVersion {
        lamport: remote_lamport,
        updated_at_ms: remote_lamport as i64 * 1000,
        device_id: remote_device_id,
    };
    let res = NoteThreeWayMerger::merge(
        base_markdown.as_deref(),
        &local_markdown,
        &local_ver,
        &remote_markdown,
        &remote_ver,
    );
    FfiNoteMergeResult {
        markdown: res.markdown,
        had_conflict: res.had_conflict,
        archived_loser: res.archived_loser,
    }
}

#[derive(uniffi::Object)]
pub struct CaptureGateHandle {
    inner: ApplicationCaptureGate,
}

#[uniffi::export]
impl CaptureGateHandle {
    #[uniffi::constructor]
    pub fn new(initially_muted: bool) -> Arc<Self> {
        Arc::new(Self {
            inner: ApplicationCaptureGate::new(initially_muted),
        })
    }

    pub fn state(&self) -> u64 {
        self.inner.state()
    }

    pub fn is_muted(&self) -> bool {
        self.inner.is_muted()
    }

    pub fn set_muted(&self, muted: bool) {
        self.inner.set_muted(muted);
    }

    pub fn unmute_if_state(&self, expected_state: u64) -> bool {
        self.inner.unmute_if_state(expected_state)
    }
}

#[derive(uniffi::Object)]
pub struct LibraryHandle {
    store: Mutex<MeetingLibraryStore>,
}

#[uniffi::export]
impl LibraryHandle {
    #[uniffi::constructor]
    pub fn open(db_path: String) -> Result<Arc<Self>, CoreFfiError> {
        let store = MeetingLibraryStore::open(Path::new(&db_path)).map_err(|e| {
            CoreFfiError::Storage {
                message: e.to_string(),
            }
        })?;
        Ok(Arc::new(Self {
            store: Mutex::new(store),
        }))
    }

    pub fn create_or_update_session(
        &self,
        session_id: String,
        title: String,
        invitation: Option<String>,
        time_zone_id: String,
        state: String,
    ) -> Result<(), CoreFfiError> {
        let now = Utc::now().timestamp();
        let mut guard = self.store.lock().unwrap();
        guard
            .upsert_session(&MeetingSessionRecord {
                session_id,
                title,
                invitation,
                room_identity: None,
                calendar_series_id: None,
                continuation_id: None,
                started_at: now,
                ended_at: None,
                time_zone_id,
                state,
                export_revision: 0,
                created_at: now,
                updated_at: now,
            })
            .map_err(|e| CoreFfiError::Storage {
                message: e.to_string(),
            })
    }

    pub fn save_note(&self, session_id: String, markdown: String) -> Result<i64, CoreFfiError> {
        let now = Utc::now().timestamp();
        let mut guard = self.store.lock().unwrap();
        let rec = guard
            .save_note(&session_id, &markdown, now)
            .map_err(|e| CoreFfiError::Storage {
                message: e.to_string(),
            })?;
        Ok(rec.revision)
    }

    pub fn search(&self, query: String, limit: u32) -> Result<Vec<FfiSearchHit>, CoreFfiError> {
        let guard = self.store.lock().unwrap();
        let hits = guard
            .search(&query, limit as usize)
            .map_err(|e| CoreFfiError::Storage {
                message: e.to_string(),
            })?;
        Ok(hits
            .into_iter()
            .map(|h| FfiSearchHit {
                id: h.id,
                session_id: h.session_id,
                title: h.title,
                snippet: h.snippet,
            })
            .collect())
    }

    pub fn list_history_summaries(
        &self,
        limit: u32,
    ) -> Result<Vec<FfiHistorySummary>, CoreFfiError> {
        let guard = self.store.lock().unwrap();
        let rows = guard
            .list_history_summaries(limit as usize)
            .map_err(|e| CoreFfiError::Storage {
                message: e.to_string(),
            })?;
        Ok(rows
            .into_iter()
            .map(|r| FfiHistorySummary {
                session_id: r.session_id,
                title: r.title,
                invitation: r.invitation,
                started_at: r.started_at,
                ended_at: r.ended_at,
                state: r.state,
                note_preview: r.note_preview,
                note_revision: r.note_revision,
            })
            .collect())
    }

    pub fn get_note(&self, session_id: String) -> Result<Option<String>, CoreFfiError> {
        let guard = self.store.lock().unwrap();
        let note = guard
            .get_note(&session_id)
            .map_err(|e| CoreFfiError::Storage {
                message: e.to_string(),
            })?;
        Ok(note.map(|n| n.markdown))
    }

    pub fn export_obsidian_note(
        &self,
        session_id: String,
        vault_dir: String,
        backup_dir: String,
    ) -> Result<String, CoreFfiError> {
        let guard = self.store.lock().unwrap();
        guard
            .export_session_to_obsidian(&session_id, Path::new(&vault_dir), Path::new(&backup_dir))
            .map_err(|e| CoreFfiError::Storage {
                message: e.to_string(),
            })
    }
}

#[derive(uniffi::Object)]
pub struct MeetingEngineHandle {
    engine: Arc<Mutex<UniversalMeetingEngine>>,
    roster_cache: Mutex<RosterOrderCache>,
    runtime: tokio::runtime::Runtime,
    local_frames: Mutex<HashMap<Uuid, FfiVideoFrame>>,
    active_shares: Mutex<HashSet<Uuid>>,
    frame_counter: AtomicU64,
    #[cfg(feature = "livekit-webrtc")]
    live_sessions: Mutex<HashMap<Uuid, LiveKitRockSession>>,
}

#[uniffi::export]
impl MeetingEngineHandle {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("CoreRust tokio runtime initialization failed");
        Arc::new(Self {
            engine: Arc::new(Mutex::new(UniversalMeetingEngine::new())),
            roster_cache: Mutex::new(RosterOrderCache::new()),
            runtime,
            local_frames: Mutex::new(HashMap::new()),
            active_shares: Mutex::new(HashSet::new()),
            frame_counter: AtomicU64::new(0),
            #[cfg(feature = "livekit-webrtc")]
            live_sessions: Mutex::new(HashMap::new()),
        })
    }

    pub fn join_fresh(&self, raw_url: String) -> Result<String, CoreFfiError> {
        let dest = JoinDestination::parse(&raw_url, None).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        let mut engine = self.engine.lock().unwrap();
        let sid = engine
            .create_session(dest)
            .map_err(|e| CoreFfiError::Session {
                message: e.to_string(),
            })?;
        let sess = engine.session_mut(&sid).unwrap();
        sess.connect_fresh().map_err(|e| CoreFfiError::Session {
            message: e.to_string(),
        })?;
        Ok(sid.to_string())
    }

    pub fn join_rock_live(
        &self,
        raw_url: String,
        display_name: String,
    ) -> Result<String, CoreFfiError> {
        let dest = JoinDestination::parse(&raw_url, None).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        let target = match &dest {
            JoinDestination::Jam(t) => t.clone(),
            _ => {
                return Err(CoreFfiError::InvalidInput {
                    message: "join_rock_live requires a Rock Jam invitation URL.".into(),
                });
            }
        };

        #[cfg(feature = "livekit-webrtc")]
        {
            let live_session = self.runtime.block_on(async {
                let creds = JamService::new()
                    .join(&target, &display_name)
                    .await
                    .map_err(|e| CoreFfiError::Session {
                        message: e.to_string(),
                    })?;
                LiveKitRockSession::connect(&creds.server_url, &creds.participant_token)
                    .await
                    .map_err(|e| CoreFfiError::Session { message: e })
            })?;

            let mut engine = self.engine.lock().unwrap();
            let sid = match engine.create_session(dest) {
                Ok(id) => id,
                Err(e) => {
                    drop(engine);
                    self.runtime.block_on(live_session.disconnect());
                    return Err(CoreFfiError::Session {
                        message: e.to_string(),
                    });
                }
            };
            if let Some(sess) = engine.session_mut(&sid) {
                sess.capture_gate = Arc::new(ApplicationCaptureGate::new_native_linked(true));
                if let Err(e) = sess.connect_fresh() {
                    engine.clear_session(&sid);
                    drop(engine);
                    self.runtime.block_on(live_session.disconnect());
                    return Err(CoreFfiError::Session {
                        message: e.to_string(),
                    });
                }
            }
            self.live_sessions.lock().unwrap().insert(sid, live_session);
            Ok(sid.to_string())
        }

        #[cfg(not(feature = "livekit-webrtc"))]
        {
            let _ = (target, display_name);
            Err(CoreFfiError::Session {
                message: "LiveKit WebRTC feature is not enabled in this build".into(),
            })
        }
    }

    pub fn set_microphone(&self, session_id: String, enabled: bool) -> Result<bool, CoreFfiError> {
        let uuid = Uuid::parse_str(&session_id).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        let mut engine = self.engine.lock().unwrap();
        let sess = engine.session_mut(&uuid).ok_or_else(|| CoreFfiError::Session {
            message: "Session not found".into(),
        })?;
        sess.set_microphone(enabled)
            .map_err(|e| CoreFfiError::Session {
                message: e.to_string(),
            })?;
        #[cfg(feature = "livekit-webrtc")]
        if let Some(live) = self.live_sessions.lock().unwrap().get(&uuid) {
            return Ok(live.set_microphone(enabled));
        }
        Ok(!sess.capture_gate.is_muted())
    }

    pub fn reconnect(&self, session_id: String, automatic: bool) -> Result<bool, CoreFfiError> {
        let uuid = Uuid::parse_str(&session_id).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        let mut engine = self.engine.lock().unwrap();
        let sess = engine.session_mut(&uuid).ok_or_else(|| CoreFfiError::Session {
            message: "Session not found".into(),
        })?;
        let kind = if automatic {
            ReconnectKind::AutomaticRecovery
        } else {
            ReconnectKind::ExplicitUserReconnect
        };
        sess.reconnect(kind).map_err(|e| CoreFfiError::Session {
            message: e.to_string(),
        })?;
        Ok(!sess.capture_gate.is_muted())
    }

    pub fn start_instant_leave(&self, session_id: String) -> Result<(), CoreFfiError> {
        let uuid = Uuid::parse_str(&session_id).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        self.local_frames.lock().unwrap().remove(&uuid);
        self.active_shares.lock().unwrap().remove(&uuid);
        #[cfg(feature = "livekit-webrtc")]
        rocknroll_media::native_webrtc_gate::set_native_capture_muted(true);

        {
            let mut engine = self.engine.lock().unwrap();
            engine.start_instant_leave(&uuid);
        }

        #[cfg(feature = "livekit-webrtc")]
        {
            let live_opt = self.live_sessions.lock().unwrap().remove(&uuid);
            let eng = Arc::clone(&self.engine);
            self.runtime.spawn(async move {
                if let Some(live) = live_opt {
                    live.disconnect().await;
                }
                eng.lock().unwrap().finish_leave_drain(&uuid, true);
            });
        }
        #[cfg(not(feature = "livekit-webrtc"))]
        {
            let eng = Arc::clone(&self.engine);
            self.runtime.spawn(async move {
                eng.lock().unwrap().finish_leave_drain(&uuid, true);
            });
        }
        Ok(())
    }

    pub fn visible_session_ids(&self) -> Vec<String> {
        self.engine
            .lock()
            .unwrap()
            .visible_session_ids()
            .into_iter()
            .map(|id| id.to_string())
            .collect()
    }

    pub fn order_participants(&self, participants: Vec<FfiParticipantInput>) -> Vec<String> {
        let mapped: Vec<RosterParticipantInput> = participants
            .into_iter()
            .map(|p| RosterParticipantInput {
                id: p.id,
                name: p.name,
                is_local: p.is_local,
                speaking: p.speaking,
                has_video: p.has_video,
                is_sharing: p.is_sharing,
            })
            .collect();
        self.roster_cache.lock().unwrap().order(&mapped)
    }

    pub fn compute_video_subscriptions(
        &self,
        ordered_ids: Vec<String>,
        page_start: u32,
        page_size: u32,
        focused_share_id: Option<String>,
        focused_camera_id: Option<String>,
        sharing_ids: Vec<String>,
    ) -> FfiViewportPlan {
        let plan = compute_viewport_subscriptions(
            &ordered_ids,
            page_start as usize,
            page_size as usize,
            focused_share_id.as_deref(),
            focused_camera_id.as_deref(),
            &sharing_ids,
        );
        FfiViewportPlan {
            subscribed_camera_ids: plan.subscribed_camera_ids,
            subscribed_share_ids: plan.subscribed_share_ids,
        }
    }

    pub fn poll_latest_video_frame(
        &self,
        session_id: String,
        after_sequence: u64,
    ) -> Option<FfiVideoFrame> {
        let uuid = Uuid::parse_str(&session_id).ok()?;
        #[cfg(feature = "livekit-webrtc")]
        if let Some(frame) = self
            .live_sessions
            .lock()
            .unwrap()
            .get(&uuid)
            .and_then(|s| s.poll_latest_video_frame(after_sequence))
        {
            return Some(FfiVideoFrame {
                sequence: frame.sequence,
                participant_id: frame.participant_id,
                is_screen_share: frame.is_screen_share,
                width: frame.width,
                height: frame.height,
                y_stride: frame.y_stride,
                u_stride: frame.u_stride,
                v_stride: frame.v_stride,
                y: frame.y,
                u: frame.u,
                v: frame.v,
            });
        }
        self.local_frames
            .lock()
            .unwrap()
            .get(&uuid)
            .filter(|f| f.sequence > after_sequence)
            .cloned()
    }

    pub fn list_live_participants(&self, session_id: String) -> Vec<FfiLiveParticipant> {
        let Ok(uuid) = Uuid::parse_str(&session_id) else {
            return Vec::new();
        };
        #[cfg(feature = "livekit-webrtc")]
        if let Some(live) = self.live_sessions.lock().unwrap().get(&uuid) {
            return live
                .list_participants()
                .into_iter()
                .map(|p| FfiLiveParticipant {
                    id: p.id,
                    name: p.name,
                    speaking: p.speaking,
                    has_video: p.has_video,
                    is_sharing: p.is_sharing,
                })
                .collect();
        }
        let _ = uuid;
        Vec::new()
    }

    pub fn start_screen_share(
        &self,
        session_id: String,
        width: u32,
        height: u32,
    ) -> Result<(), CoreFfiError> {
        let uuid = Uuid::parse_str(&session_id).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        self.active_shares.lock().unwrap().insert(uuid);
        #[cfg(feature = "livekit-webrtc")]
        if let Some(live) = self.live_sessions.lock().unwrap().get(&uuid) {
            return self
                .runtime
                .block_on(live.start_screen_share(width, height))
                .map_err(|message| CoreFfiError::Session { message });
        }
        let _ = (width, height);
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn push_screen_share_i420(
        &self,
        session_id: String,
        y: Vec<u8>,
        u: Vec<u8>,
        v: Vec<u8>,
        y_stride: u32,
        u_stride: u32,
        v_stride: u32,
        width: u32,
        height: u32,
    ) -> Result<(), CoreFfiError> {
        let uuid = Uuid::parse_str(&session_id).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        if !self.active_shares.lock().unwrap().contains(&uuid) {
            return Err(CoreFfiError::Session {
                message: "Screen share is not active".into(),
            });
        }
        #[cfg(feature = "livekit-webrtc")]
        if let Some(live) = self.live_sessions.lock().unwrap().get(&uuid) {
            return live
                .push_screen_share_i420(&y, &u, &v, y_stride, u_stride, v_stride, width, height)
                .map_err(|message| CoreFfiError::Session { message });
        }
        let seq = self.frame_counter.fetch_add(1, Ordering::AcqRel) + 1;
        self.local_frames.lock().unwrap().insert(
            uuid,
            FfiVideoFrame {
                sequence: seq,
                participant_id: "local".into(),
                is_screen_share: true,
                width,
                height,
                y_stride,
                u_stride,
                v_stride,
                y,
                u,
                v,
            },
        );
        Ok(())
    }

    pub fn stop_screen_share(&self, session_id: String) -> Result<(), CoreFfiError> {
        let uuid = Uuid::parse_str(&session_id).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        self.active_shares.lock().unwrap().remove(&uuid);
        self.local_frames.lock().unwrap().remove(&uuid);
        #[cfg(feature = "livekit-webrtc")]
        if let Some(live) = self.live_sessions.lock().unwrap().get(&uuid) {
            return self
                .runtime
                .block_on(live.stop_screen_share())
                .map_err(|message| CoreFfiError::Session { message });
        }
        Ok(())
    }

    pub fn leave(&self, session_id: String) -> Result<(), CoreFfiError> {
        let uuid = Uuid::parse_str(&session_id).map_err(|e| CoreFfiError::InvalidInput {
            message: e.to_string(),
        })?;
        self.local_frames.lock().unwrap().remove(&uuid);
        self.active_shares.lock().unwrap().remove(&uuid);
        #[cfg(feature = "livekit-webrtc")]
        if let Some(live) = self.live_sessions.lock().unwrap().remove(&uuid) {
            self.runtime.block_on(live.disconnect());
        }
        let mut engine = self.engine.lock().unwrap();
        if let Some(sess) = engine.session_mut(&uuid) {
            sess.leave(true);
        }
        engine.clear_session(&uuid);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn roundtrips_ffi_engine_and_capture_gate() {
        assert_eq!(
            is_livekit_webrtc_enabled(),
            cfg!(feature = "livekit-webrtc")
        );

        let parsed = parse_join_destination(
            "https://rock.glowsoft.ru/jams/test".into(),
            None,
        )
        .unwrap();
        assert_eq!(parsed.engine, FfiEngineKind::Community);
        assert_eq!(parsed.display_name_max_scalars, 60);

        let engine = MeetingEngineHandle::new();
        assert!(matches!(
            engine.join_rock_live("https://telemost.yandex.ru/j/987654".into(), "Win".into()),
            Err(CoreFfiError::InvalidInput { .. })
        ));
        let sid = engine
            .join_fresh("https://rock.glowsoft.ru/jams/test".into())
            .unwrap();
        assert_eq!(engine.visible_session_ids(), vec![sid.clone()]);
        assert!(engine.set_microphone(sid.clone(), true).unwrap());
        assert!(engine.reconnect(sid.clone(), true).unwrap());
        assert!(!engine.reconnect(sid.clone(), false).unwrap());

        engine.start_screen_share(sid.clone(), 4, 4).unwrap();
        engine
            .push_screen_share_i420(
                sid.clone(),
                vec![64u8; 16],
                vec![128u8; 4],
                vec![128u8; 4],
                4,
                2,
                2,
                4,
                4,
            )
            .unwrap();
        let frame = engine.poll_latest_video_frame(sid.clone(), 0).unwrap();
        assert_eq!(frame.width, 4);
        assert_eq!(frame.height, 4);
        assert!(frame.is_screen_share);
        assert!(engine
            .poll_latest_video_frame(sid.clone(), frame.sequence)
            .is_none());
        engine.stop_screen_share(sid.clone()).unwrap();

        engine.start_instant_leave(sid).unwrap();
        assert!(engine.visible_session_ids().is_empty());

        let ordered = engine.order_participants(vec![
            FfiParticipantInput {
                id: "b".into(),
                name: "Boris".into(),
                is_local: false,
                speaking: true,
                has_video: true,
                is_sharing: false,
            },
            FfiParticipantInput {
                id: "a".into(),
                name: "Anna".into(),
                is_local: true,
                speaking: false,
                has_video: false,
                is_sharing: false,
            },
        ]);
        assert_eq!(ordered, vec!["a", "b"]);

        let plan = engine.compute_video_subscriptions(ordered, 0, 4, None, Some("b".into()), vec![]);
        assert_eq!(plan.subscribed_camera_ids, vec!["b", "a"]);

        let sync_dir = tempdir().unwrap();
        let deferred = run_folder_sync_once(
            sync_dir.path().to_string_lossy().into_owned(),
            "pw".into(),
            true,
            1000,
        )
        .unwrap();
        assert_eq!(deferred.status, "deferred_during_call");

        let ok = run_folder_sync_once(
            sync_dir.path().to_string_lossy().into_owned(),
            "pw".into(),
            false,
            5_000,
        )
        .unwrap();
        assert_eq!(ok.status, "completed");
    }
}
