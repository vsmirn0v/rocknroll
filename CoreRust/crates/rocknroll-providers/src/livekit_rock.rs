use futures_util::StreamExt;
use livekit::options::TrackPublishOptions;
use livekit::prelude::*;
use livekit::webrtc::video_frame::{I420Buffer, VideoBuffer, VideoFrame, VideoRotation};
use livekit::webrtc::video_source::native::NativeVideoSource;
use livekit::webrtc::video_source::{RtcVideoSource, VideoResolution as RtcVideoResolution};
use livekit::webrtc::video_stream::native::NativeVideoStream;
use rocknroll_domain::RoomChatPacket;
use rocknroll_media::native_webrtc_gate::{is_native_capture_muted, set_native_capture_muted};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::task::JoinHandle;
use uuid::Uuid;

pub const REACTION_TOPIC: &str = "rock.reaction.v1";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveRoomSnapshot {
    pub room_name: String,
    pub local_identity: String,
    pub remote_participant_count: usize,
    pub connected: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LatestVideoFrame {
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

pub use crate::events::{ChatMessageEvent, LiveParticipantInfo, ReactionEvent};

#[derive(Debug, Serialize, Deserialize)]
struct ReactionWirePacket {
    reaction: String,
}

struct ActiveVideoTrack {
    source: NativeVideoSource,
    track_sid: TrackSid,
}

#[derive(Default)]
struct ChatDedupRing {
    order: VecDeque<String>,
    seen: HashSet<String>,
}

impl ChatDedupRing {
    fn insert(&mut self, key: String) -> bool {
        if !self.seen.insert(key.clone()) {
            return false;
        }
        self.order.push_back(key);
        if self.order.len() > 2048 {
            if let Some(evicted) = self.order.pop_front() {
                self.seen.remove(&evicted);
            }
        }
        true
    }
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn push_bounded<T>(queue: &Mutex<VecDeque<T>>, item: T, cap: usize) {
    let mut guard = queue.lock().unwrap();
    if guard.len() >= cap {
        guard.pop_front();
    }
    guard.push_back(item);
}

fn push_i420_to_source(
    source: &NativeVideoSource,
    y: &[u8],
    u: &[u8],
    v: &[u8],
    y_stride: u32,
    u_stride: u32,
    v_stride: u32,
    width: u32,
    height: u32,
    label: &str,
) -> Result<(), String> {
    if width < 2 || height < 2 {
        return Err(format!("Invalid {label} frame dimensions"));
    }
    let mut buf = I420Buffer::with_strides(width, height, y_stride, u_stride, v_stride);
    let (dy, du, dv) = buf.data_mut();
    let y_copy = dy.len().min(y.len());
    let u_copy = du.len().min(u.len());
    let v_copy = dv.len().min(v.len());
    dy[..y_copy].copy_from_slice(&y[..y_copy]);
    du[..u_copy].copy_from_slice(&u[..u_copy]);
    dv[..v_copy].copy_from_slice(&v[..v_copy]);

    let ts_us = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_micros() as i64)
        .unwrap_or(0);
    let frame = VideoFrame {
        rotation: VideoRotation::VideoRotation0,
        timestamp_us: ts_us,
        frame_metadata: None,
        buffer: buf,
    };
    source.capture_frame(&frame);
    Ok(())
}

async fn publish_native_video_track(
    room: &Room,
    source: &NativeVideoSource,
    name: &str,
    track_source: TrackSource,
    simulcast: bool,
) -> Result<TrackSid, String> {
    let track = LocalVideoTrack::create_video_track(name, RtcVideoSource::Native(source.clone()));
    let opts = TrackPublishOptions {
        source: track_source,
        simulcast,
        ..Default::default()
    };
    let pub_track = room
        .local_participant()
        .publish_track(LocalTrack::Video(track), opts)
        .await
        .map_err(|e| format!("Failed to publish {name} track: {e}"))?;
    Ok(pub_track.sid())
}

pub struct LiveKitRockSession {
    room: Room,
    events_task: JoinHandle<()>,
    stream_tasks: Arc<Mutex<HashMap<TrackSid, JoinHandle<()>>>>,
    snapshot: Arc<Mutex<LiveRoomSnapshot>>,
    participants: Arc<Mutex<HashMap<String, LiveParticipantInfo>>>,
    latest_frame: Arc<Mutex<Option<LatestVideoFrame>>>,
    participant_frames: Arc<Mutex<HashMap<String, LatestVideoFrame>>>,
    frame_seq: Arc<AtomicU64>,
    screen_share: Mutex<Option<ActiveVideoTrack>>,
    camera: Mutex<Option<ActiveVideoTrack>>,
    chat_messages: Arc<Mutex<VecDeque<ChatMessageEvent>>>,
    seen_chat: Arc<Mutex<ChatDedupRing>>,
    reactions: Arc<Mutex<VecDeque<ReactionEvent>>>,
}

impl LiveKitRockSession {
    pub async fn connect(server_url: &str, token: &str) -> Result<Self, String> {
        // Fresh joins always enforce the WebRTC M157 native ADM capture gate muted first.
        set_native_capture_muted(true);

        let (room, mut events) = Room::connect(server_url, token, RoomOptions::default())
            .await
            .map_err(|e| format!("LiveKit room connect failed: {e}"))?;

        let mut initial_participants = HashMap::new();
        for (_sid, remote) in room.remote_participants() {
            let pid = remote.identity().0;
            let name = {
                let n = remote.name();
                if n.is_empty() { pid.clone() } else { n }
            };
            initial_participants.insert(
                pid.clone(),
                LiveParticipantInfo {
                    id: pid,
                    name,
                    speaking: false,
                    has_video: false,
                    is_sharing: false,
                },
            );
        }

        let snapshot = Arc::new(Mutex::new(LiveRoomSnapshot {
            room_name: room.name(),
            local_identity: room.local_participant().identity().0,
            remote_participant_count: room.remote_participants().len(),
            connected: true,
        }));
        let participants = Arc::new(Mutex::new(initial_participants));
        let latest_frame: Arc<Mutex<Option<LatestVideoFrame>>> = Arc::new(Mutex::new(None));
        let participant_frames: Arc<Mutex<HashMap<String, LatestVideoFrame>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let frame_seq = Arc::new(AtomicU64::new(0));
        let stream_tasks = Arc::new(Mutex::new(HashMap::<TrackSid, JoinHandle<()>>::new()));
        let chat_messages = Arc::new(Mutex::new(VecDeque::new()));
        let seen_chat = Arc::new(Mutex::new(ChatDedupRing::default()));
        let reactions = Arc::new(Mutex::new(VecDeque::new()));

        let snap_ref = Arc::clone(&snapshot);
        let parts_ref = Arc::clone(&participants);
        let frame_ref = Arc::clone(&latest_frame);
        let pframes_ref = Arc::clone(&participant_frames);
        let seq_ref = Arc::clone(&frame_seq);
        let tasks_ref = Arc::clone(&stream_tasks);
        let chat_ref = Arc::clone(&chat_messages);
        let seen_ref = Arc::clone(&seen_chat);
        let react_ref = Arc::clone(&reactions);

        let events_task = tokio::spawn(async move {
            while let Some(ev) = events.recv().await {
                match ev {
                    RoomEvent::ParticipantConnected(p) => {
                        let pid = p.identity().0;
                        let name = {
                            let n = p.name();
                            if n.is_empty() { pid.clone() } else { n }
                        };
                        parts_ref.lock().unwrap().entry(pid.clone()).or_insert(
                            LiveParticipantInfo {
                                id: pid,
                                name,
                                speaking: false,
                                has_video: false,
                                is_sharing: false,
                            },
                        );
                        snap_ref.lock().unwrap().remote_participant_count =
                            parts_ref.lock().unwrap().len();
                    }
                    RoomEvent::ParticipantDisconnected(p) => {
                        let pid = p.identity().0;
                        parts_ref.lock().unwrap().remove(&pid);
                        let mut pf = pframes_ref.lock().unwrap();
                        pf.remove(&pid);
                        pf.remove(&format!("share:{pid}"));
                        snap_ref.lock().unwrap().remote_participant_count =
                            parts_ref.lock().unwrap().len();
                    }
                    RoomEvent::ActiveSpeakersChanged { speakers } => {
                        let active: HashSet<String> =
                            speakers.into_iter().map(|s| s.identity().0).collect();
                        let mut map = parts_ref.lock().unwrap();
                        for (id, info) in map.iter_mut() {
                            info.speaking = active.contains(id);
                        }
                    }
                    RoomEvent::TrackSubscribed {
                        track: RemoteTrack::Video(video_track),
                        publication,
                        participant,
                    } => {
                        let pid = participant.identity().0;
                        let is_share = publication.source() == TrackSource::Screenshare;
                        {
                            let mut map = parts_ref.lock().unwrap();
                            let entry = map.entry(pid.clone()).or_insert(LiveParticipantInfo {
                                id: pid.clone(),
                                name: pid.clone(),
                                speaking: false,
                                has_video: false,
                                is_sharing: false,
                            });
                            if is_share {
                                entry.is_sharing = true;
                            } else {
                                entry.has_video = true;
                            }
                        }

                        let sid = publication.sid();
                        let frame_sink = Arc::clone(&frame_ref);
                        let pframe_sink = Arc::clone(&pframes_ref);
                        let seq_counter = Arc::clone(&seq_ref);
                        let mut stream = NativeVideoStream::new(video_track.rtc_track());
                        let frame_key = if is_share {
                            format!("share:{pid}")
                        } else {
                            pid.clone()
                        };
                        let handle = tokio::spawn(async move {
                            while let Some(frame) = stream.next().await {
                                let i420 = frame.buffer.to_i420();
                                let w = i420.width();
                                let h = i420.height();
                                if w == 0 || h == 0 {
                                    continue;
                                }
                                let (sy, su, sv) = i420.strides();
                                let (y, u, v) = i420.data();
                                let next_seq = seq_counter.fetch_add(1, Ordering::AcqRel) + 1;
                                let built = LatestVideoFrame {
                                    sequence: next_seq,
                                    participant_id: pid.clone(),
                                    is_screen_share: is_share,
                                    width: w,
                                    height: h,
                                    y_stride: sy,
                                    u_stride: su,
                                    v_stride: sv,
                                    y: y.to_vec(),
                                    u: u.to_vec(),
                                    v: v.to_vec(),
                                };

                                pframe_sink.lock().unwrap().insert(frame_key.clone(), built.clone());

                                let mut guard = frame_sink.lock().unwrap();
                                let current_is_share =
                                    guard.as_ref().map(|f| f.is_screen_share).unwrap_or(false);
                                if is_share || !current_is_share {
                                    *guard = Some(built);
                                }
                            }
                        });
                        if let Some(prev) = tasks_ref.lock().unwrap().insert(sid, handle) {
                            prev.abort();
                        }
                    }
                    RoomEvent::TrackUnsubscribed {
                        publication,
                        participant,
                        ..
                    } => {
                        let pid = participant.identity().0;
                        let is_share = publication.source() == TrackSource::Screenshare;
                        if let Some(entry) = parts_ref.lock().unwrap().get_mut(&pid) {
                            if is_share {
                                entry.is_sharing = false;
                            } else {
                                entry.has_video = false;
                            }
                        }
                        let key = if is_share {
                            format!("share:{pid}")
                        } else {
                            pid.clone()
                        };
                        pframes_ref.lock().unwrap().remove(&key);
                        if let Some(task) = tasks_ref.lock().unwrap().remove(&publication.sid()) {
                            task.abort();
                        }
                        if is_share {
                            let mut guard = frame_ref.lock().unwrap();
                            if guard.as_ref().is_some_and(|f| f.is_screen_share) {
                                *guard = None;
                            }
                        }
                    }
                    RoomEvent::DataReceived {
                        payload,
                        topic,
                        participant,
                        ..
                    } => {
                        let sender_id = participant
                            .as_ref()
                            .map(|p| p.identity().0)
                            .unwrap_or_default();
                        let sender_name = participant
                            .as_ref()
                            .map(|p| {
                                let n = p.name();
                                if n.is_empty() { p.identity().0 } else { n }
                            })
                            .unwrap_or_else(|| "Participant".into());
                        match topic.as_deref() {
                            Some(RoomChatPacket::TOPIC) => {
                                if let Ok(pkt) = RoomChatPacket::decode(&payload) {
                                    let dedup_key = format!("{sender_id}:{}", pkt.id);
                                    if seen_ref.lock().unwrap().insert(dedup_key) {
                                        push_bounded(
                                            &chat_ref,
                                            ChatMessageEvent {
                                                id: pkt.id,
                                                sender_id,
                                                sender_name,
                                                text: pkt.text,
                                                timestamp_ms: now_ms(),
                                            },
                                            500,
                                        );
                                    }
                                }
                            }
                            Some(REACTION_TOPIC) => {
                                if let Ok(pkt) =
                                    serde_json::from_slice::<ReactionWirePacket>(&payload)
                                {
                                    if !pkt.reaction.trim().is_empty() {
                                        push_bounded(
                                            &react_ref,
                                            ReactionEvent {
                                                sender_id,
                                                sender_name,
                                                reaction: pkt.reaction,
                                                timestamp_ms: now_ms(),
                                            },
                                            128,
                                        );
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                    RoomEvent::Disconnected { .. } => {
                        snap_ref.lock().unwrap().connected = false;
                        break;
                    }
                    _ => {}
                }
            }
        });

        Ok(Self {
            room,
            events_task,
            stream_tasks,
            snapshot,
            participants,
            latest_frame,
            participant_frames,
            frame_seq,
            screen_share: Mutex::new(None),
            camera: Mutex::new(None),
            chat_messages,
            seen_chat,
            reactions,
        })
    }

    pub fn set_microphone(&self, enabled: bool) -> bool {
        set_native_capture_muted(!enabled);
        !is_native_capture_muted()
    }

    pub fn snapshot(&self) -> LiveRoomSnapshot {
        self.snapshot.lock().unwrap().clone()
    }

    pub fn poll_latest_video_frame(&self, after_sequence: u64) -> Option<LatestVideoFrame> {
        self.latest_frame
            .lock()
            .unwrap()
            .as_ref()
            .filter(|f| f.sequence > after_sequence)
            .cloned()
    }

    pub fn poll_participant_video_frames(
        &self,
        after_sequence: u64,
        subscribed_ids: &[String],
    ) -> Vec<LatestVideoFrame> {
        let want: HashSet<&str> = subscribed_ids.iter().map(String::as_str).collect();
        self.participant_frames
            .lock()
            .unwrap()
            .values()
            .filter(|f| {
                f.sequence > after_sequence
                    && (want.is_empty() || want.contains(f.participant_id.as_str()))
            })
            .cloned()
            .collect()
    }

    pub fn list_participants(&self) -> Vec<LiveParticipantInfo> {
        self.participants.lock().unwrap().values().cloned().collect()
    }

    pub async fn start_screen_share(&self, width: u32, height: u32) -> Result<(), String> {
        let _ = self.stop_screen_share().await;
        let source = NativeVideoSource::new(
            RtcVideoResolution {
                width: width.max(2),
                height: height.max(2),
            },
            true,
        );
        let track_sid =
            publish_native_video_track(&self.room, &source, "screen", TrackSource::Screenshare, false)
                .await?;
        *self.screen_share.lock().unwrap() = Some(ActiveVideoTrack { source, track_sid });
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn push_screen_share_i420(
        &self,
        y: &[u8],
        u: &[u8],
        v: &[u8],
        y_stride: u32,
        u_stride: u32,
        v_stride: u32,
        width: u32,
        height: u32,
    ) -> Result<(), String> {
        let source = self
            .screen_share
            .lock()
            .unwrap()
            .as_ref()
            .map(|a| a.source.clone())
            .ok_or_else(|| "Screen share is not active".to_string())?;
        push_i420_to_source(
            &source,
            y,
            u,
            v,
            y_stride,
            u_stride,
            v_stride,
            width,
            height,
            "screen share",
        )
    }

    pub async fn stop_screen_share(&self) -> Result<(), String> {
        let prev = self.screen_share.lock().unwrap().take();
        if let Some(active) = prev {
            self.room
                .local_participant()
                .unpublish_track(&active.track_sid)
                .await
                .map_err(|e| format!("Failed to unpublish screen share track: {e}"))?;
        }
        Ok(())
    }

    pub async fn start_camera(&self, width: u32, height: u32) -> Result<(), String> {
        let _ = self.stop_camera().await;
        let source = NativeVideoSource::new(
            RtcVideoResolution {
                width: width.max(2),
                height: height.max(2),
            },
            false,
        );
        let track_sid =
            publish_native_video_track(&self.room, &source, "camera", TrackSource::Camera, true)
                .await?;
        *self.camera.lock().unwrap() = Some(ActiveVideoTrack { source, track_sid });
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn push_camera_i420(
        &self,
        y: &[u8],
        u: &[u8],
        v: &[u8],
        y_stride: u32,
        u_stride: u32,
        v_stride: u32,
        width: u32,
        height: u32,
    ) -> Result<(), String> {
        let source = self
            .camera
            .lock()
            .unwrap()
            .as_ref()
            .map(|a| a.source.clone())
            .ok_or_else(|| "Camera is not active".to_string())?;
        push_i420_to_source(
            &source,
            y,
            u,
            v,
            y_stride,
            u_stride,
            v_stride,
            width,
            height,
            "camera",
        )
    }

    pub async fn stop_camera(&self) -> Result<(), String> {
        let prev = self.camera.lock().unwrap().take();
        if let Some(active) = prev {
            self.room
                .local_participant()
                .unpublish_track(&active.track_sid)
                .await
                .map_err(|e| format!("Failed to unpublish camera track: {e}"))?;
        }
        Ok(())
    }

    pub async fn send_chat_message(&self, text: &str) -> Result<ChatMessageEvent, String> {
        let id = Uuid::new_v4().to_string();
        let pkt = RoomChatPacket::new(id.clone(), text.to_string());
        let payload = pkt.encode().map_err(|e| e.to_string())?;
        self.room
            .local_participant()
            .publish_data(DataPacket {
                payload,
                topic: Some(RoomChatPacket::TOPIC.to_string()),
                reliable: true,
                destination_identities: Vec::new(),
            })
            .await
            .map_err(|e| format!("Failed to publish chat packet: {e}"))?;

        let local = self.room.local_participant();
        let sender_id = local.identity().0;
        let sender_name = {
            let n = local.name();
            if n.is_empty() { sender_id.clone() } else { n }
        };
        let _ = self.seen_chat.lock().unwrap().insert(format!("{sender_id}:{id}"));
        Ok(ChatMessageEvent {
            id,
            sender_id,
            sender_name,
            text: pkt.text,
            timestamp_ms: now_ms(),
        })
    }

    pub async fn send_reaction(&self, reaction: &str) -> Result<ReactionEvent, String> {
        let clean = reaction.trim();
        if clean.is_empty() {
            return Err("Reaction cannot be empty".into());
        }
        let payload = serde_json::to_vec(&ReactionWirePacket {
            reaction: clean.to_string(),
        })
        .map_err(|e| e.to_string())?;
        self.room
            .local_participant()
            .publish_data(DataPacket {
                payload,
                topic: Some(REACTION_TOPIC.to_string()),
                reliable: false,
                destination_identities: Vec::new(),
            })
            .await
            .map_err(|e| format!("Failed to publish reaction packet: {e}"))?;

        let local = self.room.local_participant();
        let sender_id = local.identity().0;
        let sender_name = {
            let n = local.name();
            if n.is_empty() { sender_id.clone() } else { n }
        };
        Ok(ReactionEvent {
            sender_id,
            sender_name,
            reaction: clean.to_string(),
            timestamp_ms: now_ms(),
        })
    }

    pub fn drain_chat_messages(&self) -> Vec<ChatMessageEvent> {
        self.chat_messages.lock().unwrap().drain(..).collect()
    }

    pub fn drain_reactions(&self) -> Vec<ReactionEvent> {
        self.reactions.lock().unwrap().drain(..).collect()
    }

    pub async fn disconnect(self) {
        set_native_capture_muted(true);
        let _ = self.stop_screen_share().await;
        let _ = self.stop_camera().await;
        for (_, task) in self.stream_tasks.lock().unwrap().drain() {
            task.abort();
        }
        self.events_task.abort();
        let _ = self.room.close().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jam_service::JamService;
    use rocknroll_domain::JamTarget;

    #[tokio::test]
    #[ignore = "live network smoke test against rock.glowsoft.ru/jams/test"]
    async fn live_rock_test_room_join_muted_and_leave() {
        let target = JamTarget::parse("https://rock.glowsoft.ru/jams/test").unwrap();
        let creds = JamService::new()
            .join(&target, "WinSmokeBot")
            .await
            .expect("JamService join failed");
        let session = LiveKitRockSession::connect(&creds.server_url, &creds.participant_token)
            .await
            .expect("LiveKitRockSession connect failed");

        assert!(is_native_capture_muted());
        let snap = session.snapshot();
        assert!(snap.connected);
        println!("Connected to Rock room: {:?}", snap);

        session.disconnect().await;
        assert!(is_native_capture_muted());
    }
}
