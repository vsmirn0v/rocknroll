use crate::author_support::{
    load_embedded_support_catalog, should_show_quiet_support_reminder, SupportCatalog,
};
use crate::i18n::{strings, AppLocale};
use crate::instance::start_instance_listener;
use crate::presenter::{InkStroke, PresenterLayout, PresenterState};
use crate::self_integrate::{needs_user_appimage_integration, perform_user_integration};
use crate::updater::{check_updates_combined, UpdateChannel, UpdateCheckReport};
#[cfg(feature = "livekit-webrtc")]
use crate::video_widget::{PlanarFrameData, VideoColorMatrix};
use crate::video_widget::{
    software_render_forced, video_tile_view, DecodedVideoFrame, FrameCacheKey,
    MeetingSnapshotStore, VideoSourceKind,
};
use std::collections::HashSet;
use chrono::Utc;
use iced::keyboard::{self, key::Named, Key, Modifiers};
use iced::widget::{
    button, column, container, horizontal_space, pick_list, row, scrollable, text, text_input,
    toggler, vertical_rule,
};
use iced::{window, Alignment, Element, Length, Size, Subscription, Task, Theme};
use pulldown_cmark::{Event as MdEvent, Options as MdOptions, Parser as MdParser, Tag, TagEnd};
use rocknroll_ai::{
    build_attention_judge_prompt, download_and_verify_model, has_cuda12_pack,
    load_assistant_skills, model_status, models_root, parse_judge_response, pinned_listen_models,
    select_ort_execution_provider, AssistantSkillDoc, AttentionDecision, AttentionPromptConfig,
    ListenModelEntry, LlmProviderKind, ModelInstallStatus,
};
use rocknroll_domain::{
    compute_viewport_subscriptions, CatchUpTimeline, DiagnosticRingBuffer, JitsiTarget,
    JoinDestination, MeetingEngineKind, MeetingInputPolicy, MeetingReaction, MissedReason,
    RecentRoom, RecentRooms, RosterOrderCache, RosterParticipantInput, TranscriptSegment,
};
use rocknroll_library::{
    default_user_data_dir, ExportMode, MeetingHistorySummary, MeetingLibraryStore,
    MeetingSessionRecord, ObsidianExporter, SearchHit,
};
use rocknroll_linux_platform::{
    build_cdp_launch_plan, build_echo_free_capture_plan, check_screencast_portal_available,
    compute_compositor_capabilities, detect_desktop_environment, enumerate_v4l2_cameras,
    find_installed_chromium, inhibit_idle, is_on_battery, open_external_url,
    pkexec_install_udev_rule_args, probe_audio_runtime, probe_status_notifier_watcher,
    scan_hid_telephony_devices, send_desktop_notification, AudioBackendKind, AudioSnapshot,
    CompositorCapabilities, HidTelephonyDevice, V4l2CameraDevice, WindowCloseAction,
};
use rocknroll_mcp::{default_mcp_socket_path, LinuxMcpSocketServer, McpProfile, McpServer};
use rocknroll_media::{ClonedVoiceBackendRouter, VoiceBackend, VoiceReadiness};
#[cfg(feature = "livekit-webrtc")]
use rocknroll_providers::LiveKitRockSession;
use rocknroll_providers::{
    GuestBootstrapService, JamService, JitsiBootstrapService, JitsiLiveSession, JitsiPreparedRoom,
    UniversalMeetingEngine,
};
use rocknroll_sync::{
    run_folder_sync_bounded, CloudZoneSession, SyncPolicyOutcome, SyncZoneKind, SyncZoneRecord,
};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use url::Url;
use uuid::Uuid;

const GALLERY_PAGE_SIZE: usize = 6;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActiveTab {
    Home,
    Meeting,
    Notes,
    History,
    Assistant,
    Settings,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HardwareStatus {
    pub audio: AudioSnapshot,
    pub cameras: Vec<V4l2CameraDevice>,
    pub hid_devices: Vec<HidTelephonyDevice>,
    pub portal_screencast: bool,
    pub on_battery: bool,
    pub chromium_path: Option<PathBuf>,
    pub compositor: CompositorCapabilities,
}

impl Default for HardwareStatus {
    fn default() -> Self {
        let is_wayland = std::env::var_os("WAYLAND_DISPLAY").is_some();
        let has_xwayland = std::env::var_os("DISPLAY").is_some();
        let desktop = detect_desktop_environment(
            std::env::var("XDG_CURRENT_DESKTOP").ok().as_deref(),
            is_wayland,
        );
        let data_dir = default_user_data_dir();
        Self {
            audio: AudioSnapshot {
                backend: AudioBackendKind::Synthetic,
                inputs: Vec::new(),
                outputs: Vec::new(),
                active_input_id: None,
                active_output_id: None,
                bluetooth_hfp_warning: None,
            },
            cameras: Vec::new(),
            hid_devices: Vec::new(),
            portal_screencast: false,
            on_battery: false,
            chromium_path: find_installed_chromium(&data_dir).map(|(p, _)| p),
            compositor: compute_compositor_capabilities(is_wayland, has_xwayland, desktop, false),
        }
    }
}

#[allow(dead_code)]
#[derive(Debug, Clone)]
pub struct ResolvedJoin {
    pub dest: JoinDestination,
    pub canonical_url: String,
    pub livekit_creds: Option<(String, String)>,
    pub jitsi_prepared: Option<JitsiPreparedRoom>,
    pub label_override: Option<String>,
}

#[derive(Debug, Clone)]
pub enum Message {
    Tick,
    JoinInputChanged(String),
    DisplayNameChanged(String),
    SelectTab(ActiveTab),
    StartInstantMeeting,
    JoinSubmitted,
    JoinUrl(String),
    JoinResolved(Result<ResolvedJoin, String>),
    #[cfg(feature = "livekit-webrtc")]
    LiveKitConnected(Uuid, Result<Arc<LiveKitSessionHolder>, String>),
    JitsiConnected(Uuid, Result<Arc<JitsiLiveSession>, String>),
    JitsiActionDone(Result<(), String>),
    InstantLeave,
    LeaveDrained(Uuid, Option<JoinDestination>),
    ToggleMute,
    ToggleCamera,
    ToggleScreenShare,
    TogglePresenter,
    SelectPresenterLayout(PresenterLayout),
    PresenterAddDemoStroke,
    PresenterUndo,
    PresenterRedo,
    PresenterClearInk,
    CaptureSnapshot(String),
    NextGalleryPage,
    PrevGalleryPage,
    PinParticipant(Option<String>),
    ChatDraftChanged(String),
    SendChat,
    SendReaction(MeetingReaction),
    NoteBodyChanged(String),
    ToggleNotePreview,
    SaveCurrentNote,
    ExportNoteMarkdown,
    RunObsidianSync,
    SearchHistoryChanged(String),
    AssistantRuleChanged(String),
    EvaluateAttentionDemo,
    DownloadModel(String),
    ModelDownloaded(String, Result<PathBuf, String>),
    SelectLocale(AppLocale),
    SelectUpdateChannel(UpdateChannel),
    CheckUpdates,
    UpdateChecked(Result<UpdateCheckReport, String>),
    RunSelfIntegration,
    InstallHidUdevRule,
    RunSyncCycle,
    OpenPipWindow,
    ClosePipWindow,
    WindowCloseRequested(window::Id),
    WindowOpened(window::Id),
    HardwareProbed(HardwareStatus),
    OpenExternalUrl(String),
    LinkSupportClicked,
    KeyPressed(Key, Modifiers),
    KeyReleased(Key, Modifiers),
    PollInstanceRequests,
}

#[cfg(feature = "livekit-webrtc")]
pub struct LiveKitSessionHolder(pub Mutex<Option<LiveKitRockSession>>);

#[cfg(feature = "livekit-webrtc")]
impl std::fmt::Debug for LiveKitSessionHolder {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let active = self.0.lock().map(|guard| guard.is_some()).unwrap_or(false);
        f.debug_struct("LiveKitSessionHolder")
            .field("active", &active)
            .finish()
    }
}

#[allow(dead_code)]
#[derive(Debug)]
pub struct CallUiState {
    pub active_session_id: Uuid,
    pub room_label: String,
    pub engine_kind: MeetingEngineKind,
    pub invitation: String,
    pub muted: bool,
    pub camera_on: bool,
    pub screen_share_on: bool,
    pub ptt_active: bool,
    pub roster_cache: RosterOrderCache,
    pub ordered_ids: Vec<String>,
    pub participants: Vec<RosterParticipantInput>,
    pub gallery_page: usize,
    pub focused_participant: Option<String>,
    pub chat_messages: Vec<(String, String)>,
    pub chat_draft: String,
    pub timeline: CatchUpTimeline,
    #[cfg(feature = "livekit-webrtc")]
    pub livekit: Option<Arc<LiveKitSessionHolder>>,
    pub jitsi: Option<Arc<JitsiLiveSession>>,
    pub last_video_seq: u64,
}

pub struct RockLinuxApp {
    pub main_window: window::Id,
    pub pip_window: Option<window::Id>,
    pub active_tab: ActiveTab,
    pub locale: AppLocale,
    pub data_dir: PathBuf,
    pub store: Option<MeetingLibraryStore>,
    pub engine: UniversalMeetingEngine,
    pub snapshots: MeetingSnapshotStore,
    pub call: Option<CallUiState>,
    pub join_input: String,
    pub display_name: String,
    pub recents: RecentRooms,
    pub history: Vec<MeetingHistorySummary>,
    pub history_query: String,
    pub history_hits: Vec<SearchHit>,
    pub note_session_id: Option<String>,
    pub note_markdown: String,
    pub note_preview_mode: bool,
    pub obsidian_vault_dir: String,
    pub obsidian_conflict_banner: Option<String>,
    pub presenter: PresenterState,
    pub models: Vec<ListenModelEntry>,
    pub model_download_status: String,
    pub skills: Vec<AssistantSkillDoc>,
    pub assistant_extra_rules: String,
    pub last_judge_decision: Option<AttentionDecision>,
    pub voice_router: ClonedVoiceBackendRouter,
    pub hardware: HardwareStatus,
    pub update_channel: UpdateChannel,
    pub update_status: String,
    pub sync_status: String,
    pub toast: Option<(String, Instant)>,
    pub input_focused: bool,
    pub needs_integration: bool,
    pub integration_status: String,
    pub support_catalog: Option<SupportCatalog>,
    pub support_linked: bool,
    pub diagnostics: DiagnosticRingBuffer,
    pub frame_gen: u64,
    pub external_rx: mpsc::UnboundedReceiver<Option<String>>,
    pub mcp_socket_ready: bool,
}

impl RockLinuxApp {
    pub fn boot(initial_url: Option<String>, data_dir: PathBuf) -> (Self, Task<Message>) {
        let db_path = data_dir.join("MeetingLibrary").join("library.sqlite3");
        let store = MeetingLibraryStore::open(&db_path).ok();
        let history = store
            .as_ref()
            .and_then(|s| s.list_history_summaries(40).ok())
            .unwrap_or_default();

        let mcp_socket_ready = default_mcp_socket_path()
            .ok()
            .and_then(|sock| {
                let mcp_store = MeetingLibraryStore::open(&db_path).ok()?;
                let server = McpServer::new(McpProfile::Native, mcp_store);
                LinuxMcpSocketServer::start(sock, Arc::new(Mutex::new(server)))
                    .ok()
                    .map(|s| {
                        std::mem::forget(s);
                        true
                    })
            })
            .unwrap_or(false);

        let (tx, external_rx) = mpsc::unbounded_channel();
        let _ = start_instance_listener(tx);

        let (main_window, open_task) = window::open(window::Settings {
            size: Size::new(1240.0, 820.0),
            min_size: Some(Size::new(900.0, 620.0)),
            exit_on_close_request: false,
            ..Default::default()
        });

        let skills_dir = data_dir.join("Skills");
        let skills = load_assistant_skills(&skills_dir);
        let mut voice_router = ClonedVoiceBackendRouter::default();
        voice_router.set_readiness(VoiceBackend::Cpu, VoiceReadiness::Ready);

        let mut recents = RecentRooms::default();
        if let Ok(default_url) = Url::parse("https://rock.glowsoft.ru/jams/test") {
            recents.items.push(RecentRoom {
                invitation_url: default_url,
                title: "Rock Public Test Jam".into(),
                alias: None,
                identifier: "test".into(),
                is_starred: false,
                last_joined: Utc::now(),
                favorite_position: None,
                has_been_joined: Some(true),
                engine: Some(MeetingEngineKind::Community),
                latest_invitation_url: None,
            });
        }

        let app = Self {
            main_window,
            pip_window: None,
            active_tab: ActiveTab::Home,
            locale: AppLocale::from_env(),
            data_dir: data_dir.clone(),
            store,
            engine: UniversalMeetingEngine::new(),
            snapshots: MeetingSnapshotStore::new(),
            call: None,
            join_input: initial_url.clone().unwrap_or_default(),
            display_name: whoami_fallback(),
            recents,
            history,
            history_query: String::new(),
            history_hits: Vec::new(),
            note_session_id: None,
            note_markdown: String::from("# Meeting Notes\n\n- Action items\n- Key decisions\n"),
            note_preview_mode: false,
            obsidian_vault_dir: String::new(),
            obsidian_conflict_banner: None,
            presenter: PresenterState::default(),
            models: pinned_listen_models(),
            model_download_status: String::from("Ready"),
            skills,
            assistant_extra_rules: String::new(),
            last_judge_decision: None,
            voice_router,
            hardware: HardwareStatus::default(),
            update_channel: UpdateChannel::Stable,
            update_status: String::from("Up to date (v0.3.0)"),
            sync_status: String::from("Idle"),
            toast: None,
            input_focused: false,
            needs_integration: needs_user_appimage_integration(),
            integration_status: if needs_user_appimage_integration() {
                "Portable AppImage (click to integrate into desktop)".into()
            } else {
                "Desktop & conferenceguest:// handler active".into()
            },
            support_catalog: load_embedded_support_catalog(),
            support_linked: false,
            diagnostics: DiagnosticRingBuffer::new(256),
            frame_gen: 1,
            external_rx,
            mcp_socket_ready,
        };

        let probe_data_dir = data_dir;
        let probe_task =
            Task::perform(probe_hardware_async(probe_data_dir), Message::HardwareProbed);
        let mut tasks = vec![open_task.map(Message::WindowOpened), probe_task];
        if let Some(url) = initial_url {
            tasks.push(Task::done(Message::JoinUrl(url)));
        }

        (app, Task::batch(tasks))
    }

    pub fn title(&self, window_id: window::Id) -> String {
        if self.pip_window == Some(window_id) {
            return "Rock'n'Roll PiP".into();
        }
        let s = strings(self.locale);
        if let Some(call) = &self.call {
            format!("{} — {}", s.app_title, call.room_label)
        } else {
            s.app_title.to_string()
        }
    }

    pub fn theme(&self, _window_id: window::Id) -> Theme {
        Theme::Dark
    }

    pub fn subscription(&self) -> Subscription<Message> {
        let ticks = time_tick_subscription();
        let close_reqs = window::close_requests().map(Message::WindowCloseRequested);
        let keys_down = keyboard::on_key_press(|k, m| Some(Message::KeyPressed(k, m)));
        let keys_up = keyboard::on_key_release(|k, m| Some(Message::KeyReleased(k, m)));
        Subscription::batch([ticks, close_reqs, keys_down, keys_up])
    }

    pub fn update(&mut self, message: Message) -> Task<Message> {
        match message {
            Message::Tick => {
                self.frame_gen = self.frame_gen.wrapping_add(1);
                if let Some((_, until)) = self.toast {
                    if Instant::now() >= until {
                        self.toast = None;
                    }
                }
                if let Some(call) = &mut self.call {
                    #[cfg(feature = "livekit-webrtc")]
                    if let Some(holder) = &call.livekit {
                        if let Ok(guard) = holder.0.lock() {
                            if let Some(sess) = guard.as_ref() {
                                if let Some(vf) = sess.poll_latest_video_frame(call.last_video_seq) {
                                    call.last_video_seq = vf.sequence;
                                    let kind = if vf.is_screen_share {
                                        VideoSourceKind::Screen
                                    } else {
                                        VideoSourceKind::Camera
                                    };
                                    self.snapshots.update_frame_for(
                                        kind,
                                        DecodedVideoFrame {
                                            participant_id: vf.participant_id,
                                            width: vf.width,
                                            height: vf.height,
                                            color_matrix: VideoColorMatrix::Bt709Limited,
                                            data: PlanarFrameData::I420 {
                                                y: vf.y,
                                                u: vf.u,
                                                v: vf.v,
                                            },
                                            generation: vf.sequence,
                                        },
                                    );
                                }
                                let live_parts = sess.list_participants();
                                if !live_parts.is_empty() {
                                    let mut next = Vec::with_capacity(live_parts.len() + 1);
                                    next.push(RosterParticipantInput {
                                        id: "local-self".into(),
                                        name: self.display_name.clone(),
                                        is_local: true,
                                        speaking: !call.muted,
                                        has_video: call.camera_on,
                                        is_sharing: call.screen_share_on,
                                    });
                                    for lp in live_parts {
                                        next.push(RosterParticipantInput {
                                            id: lp.id,
                                            name: lp.name,
                                            is_local: false,
                                            speaking: lp.speaking,
                                            has_video: lp.has_video,
                                            is_sharing: lp.is_sharing,
                                        });
                                    }
                                    call.ordered_ids = call.roster_cache.order(&next);
                                    call.participants = next;
                                    let active_keys: HashSet<FrameCacheKey> = call
                                        .participants
                                        .iter()
                                        .flat_map(|p| {
                                            let mut keys = Vec::new();
                                            if p.is_sharing {
                                                keys.push(FrameCacheKey {
                                                    participant_id: p.id.clone(),
                                                    kind: VideoSourceKind::Screen,
                                                });
                                            }
                                            if p.has_video {
                                                keys.push(FrameCacheKey {
                                                    participant_id: p.id.clone(),
                                                    kind: VideoSourceKind::Camera,
                                                });
                                            }
                                            keys
                                        })
                                        .collect();
                                    self.snapshots.retain_active(&active_keys);
                                }
                            }
                        }
                    }
                    let mut jitsi_reaction_toast: Option<String> = None;
                    if let Some(jitsi) = call.jitsi.clone() {
                        let live_parts = jitsi.list_participants();
                        let mut next = Vec::with_capacity(live_parts.len() + 1);
                        next.push(RosterParticipantInput {
                            id: "local-self".into(),
                            name: self.display_name.clone(),
                            is_local: true,
                            speaking: !call.muted,
                            has_video: call.camera_on,
                            is_sharing: call.screen_share_on,
                        });
                        for lp in live_parts {
                            next.push(RosterParticipantInput {
                                id: lp.id,
                                name: lp.name,
                                is_local: false,
                                speaking: lp.speaking,
                                has_video: lp.has_video,
                                is_sharing: lp.is_sharing,
                            });
                        }
                        call.ordered_ids = call.roster_cache.order(&next);
                        call.participants = next;
                        let active_keys: HashSet<FrameCacheKey> = call
                            .participants
                            .iter()
                            .flat_map(|p| {
                                let mut keys = Vec::new();
                                if p.is_sharing {
                                    keys.push(FrameCacheKey {
                                        participant_id: p.id.clone(),
                                        kind: VideoSourceKind::Screen,
                                    });
                                }
                                if p.has_video {
                                    keys.push(FrameCacheKey {
                                        participant_id: p.id.clone(),
                                        kind: VideoSourceKind::Camera,
                                    });
                                }
                                keys
                            })
                            .collect();
                        self.snapshots.retain_active(&active_keys);
                        for chat in jitsi.drain_chat_messages() {
                            call.chat_messages.push((chat.sender_name, chat.text));
                        }
                        for react in jitsi.drain_reactions() {
                            jitsi_reaction_toast =
                                Some(format!("{}: {}", react.sender_name, react.reaction));
                        }
                    }
                    let has_live_backend = {
                        #[cfg(feature = "livekit-webrtc")]
                        let livekit_active = call.livekit.is_some();
                        #[cfg(not(feature = "livekit-webrtc"))]
                        let livekit_active = false;
                        livekit_active || call.jitsi.is_some()
                    };
                    if !has_live_backend {
                        for p in &call.participants {
                            if self.snapshots.latest_frame(&p.id).is_none() {
                                let frame = DecodedVideoFrame::dummy_color_bars(
                                    &p.id,
                                    320,
                                    180,
                                    self.frame_gen,
                                );
                                self.snapshots.update_frame(frame);
                            }
                        }
                    }
                    if let Some(toast) = jitsi_reaction_toast {
                        self.show_toast(toast);
                    }
                }
                return Task::done(Message::PollInstanceRequests);
            }
            Message::PollInstanceRequests => {
                while let Ok(req) = self.external_rx.try_recv() {
                    if let Some(url) = req {
                        return Task::done(Message::JoinUrl(url));
                    } else {
                        return window::gain_focus(self.main_window);
                    }
                }
            }
            Message::JoinInputChanged(val) => {
                self.input_focused = true;
                self.join_input = val;
            }
            Message::DisplayNameChanged(val) => {
                self.input_focused = true;
                self.display_name = val;
            }
            Message::SelectTab(tab) => {
                self.input_focused = false;
                self.active_tab = tab;
            }
            Message::StartInstantMeeting => {
                let slug = format!("jam-{}", &Uuid::new_v4().simple().to_string()[..8]);
                let url = format!("https://rock.glowsoft.ru/jams/{slug}");
                self.join_input = url.clone();
                let s = strings(self.locale);
                self.show_toast(s.invite_copied_toast);
                return Task::batch([
                    iced::clipboard::write(url.clone()),
                    Task::done(Message::JoinUrl(url)),
                ]);
            }
            Message::JoinSubmitted => {
                self.input_focused = false;
                let input = self.join_input.trim().to_string();
                if !input.is_empty() {
                    return Task::done(Message::JoinUrl(input));
                }
            }
            Message::JoinUrl(raw) => {
                self.show_toast("Connecting muted…");
                let display = self.display_name.clone();
                return Task::perform(resolve_join_async(raw, display), Message::JoinResolved);
            }
            Message::JoinResolved(Ok(resolved)) => {
                let ResolvedJoin {
                    dest,
                    canonical_url,
                    livekit_creds,
                    jitsi_prepared,
                    label_override,
                } = resolved;
                let engine_kind = dest.engine_kind();
                let room_label = label_override.unwrap_or_else(|| match &dest {
                    JoinDestination::Jam(j) => format!("Jam: {}", j.jam_id),
                    JoinDestination::Guest(g) => format!("Room: {}", g.room_id),
                    JoinDestination::Telemost(t) => format!("Telemost: {}", t.room_id),
                    JoinDestination::Trueconf(tc) => format!("TrueConf: {}", tc.room_id),
                    JoinDestination::Jitsi(js) => format!("Jitsi: {}", js.room_id),
                });

                if let Ok(parsed_url) = Url::parse(&canonical_url) {
                    self.recents.items.retain(|r| r.invitation_url != parsed_url);
                    self.recents.items.insert(
                        0,
                        RecentRoom {
                            invitation_url: parsed_url,
                            title: room_label.clone(),
                            alias: None,
                            identifier: room_label.clone(),
                            is_starred: false,
                            last_joined: Utc::now(),
                            favorite_position: None,
                            has_been_joined: Some(true),
                            engine: Some(engine_kind),
                            latest_invitation_url: None,
                        },
                    );
                }

                match self.engine.queue_or_create_session(dest.clone()) {
                    Ok(Some(session_id)) => {
                        if let Some(sess) = self.engine.session_mut(&session_id) {
                            let _ = sess.connect_fresh();
                        }
                        self.setup_call_state(session_id, room_label, engine_kind, canonical_url);
                        let inhibit_task = Task::perform(
                            async { inhibit_idle("Active Rock'n'Roll call").await.ok() },
                            |_| Message::Tick,
                        );
                        let mut tasks = vec![inhibit_task];
                        if let Some(prepared) = jitsi_prepared {
                            tasks.push(Task::perform(
                                JitsiLiveSession::connect(prepared),
                                move |res| Message::JitsiConnected(session_id, res),
                            ));
                        }
                        #[cfg(feature = "livekit-webrtc")]
                        if let Some((server_url, token)) = livekit_creds {
                            tasks.push(Task::perform(
                                async move {
                                    LiveKitRockSession::connect(&server_url, &token)
                                        .await
                                        .map(|s| Arc::new(LiveKitSessionHolder(Mutex::new(Some(s)))))
                                },
                                move |res| Message::LiveKitConnected(session_id, res),
                            ));
                        }
                        let _ = livekit_creds;
                        return Task::batch(tasks);
                    }
                    Ok(None) => {
                        self.show_toast("Leaving previous call, queued next join…");
                    }
                    Err(e) => {
                        self.show_toast(format!("Cannot join: {e}"));
                    }
                }
            }
            #[cfg(feature = "livekit-webrtc")]
            Message::LiveKitConnected(sid, Ok(holder)) => {
                if let Some(call) = &mut self.call {
                    if call.active_session_id == sid {
                        call.livekit = Some(holder);
                        self.show_toast("Connected live WebRTC audio/video (muted)");
                    }
                }
            }
            #[cfg(feature = "livekit-webrtc")]
            Message::LiveKitConnected(_sid, Err(e)) => {
                self.diagnostics.push(format!("livekit_connect_error: {e}"));
                self.show_toast(format!("WebRTC media connect warning: {e}"));
            }
            Message::JitsiConnected(sid, Ok(sess)) => {
                if let Some(call) = &mut self.call {
                    if call.active_session_id == sid {
                        call.jitsi = Some(sess);
                        self.show_toast("Connected live Jitsi XMPP/Jingle (muted)");
                    }
                }
            }
            Message::JitsiConnected(_sid, Err(e)) => {
                self.diagnostics.push(format!("jitsi_connect_error: {e}"));
                self.show_toast(format!("Jitsi live connect warning: {e}"));
            }
            Message::JitsiActionDone(Ok(())) => {}
            Message::JitsiActionDone(Err(e)) => {
                self.diagnostics.push(format!("jitsi_action_error: {e}"));
                self.show_toast(format!("Jitsi action error: {e}"));
            }
            Message::JoinResolved(Err(err)) => {
                self.diagnostics.push(format!("join_error: {err}"));
                self.show_toast(format!("Join failed: {err}"));
            }
            Message::InstantLeave => {
                if let Some(mut call) = self.call.take() {
                    let sid = call.active_session_id;
                    let _ = self.engine.start_instant_leave(&sid);
                    self.snapshots.clear();
                    self.active_tab = ActiveTab::Home;
                    self.sync_status = "Syncing post-call notes".into();
                    let close_pip = if let Some(pip) = self.pip_window.take() {
                        window::close(pip)
                    } else {
                        Task::none()
                    };
                    let jitsi_session = call.jitsi.take();
                    #[cfg(feature = "livekit-webrtc")]
                    let livekit_holder = call.livekit.take();
                    let _ = &mut call;
                    let drain_task = Task::perform(
                        async move {
                            if let Some(jitsi) = jitsi_session {
                                jitsi.disconnect().await;
                            }
                            #[cfg(feature = "livekit-webrtc")]
                            if let Some(holder) = livekit_holder {
                                let sess = holder.0.lock().ok().and_then(|mut g| g.take());
                                if let Some(s) = sess {
                                    s.disconnect().await;
                                }
                            }
                            tokio::time::sleep(Duration::from_millis(60)).await;
                            sid
                        },
                        |id| Message::LeaveDrained(id, None),
                    );
                    return Task::batch([close_pip, drain_task]);
                }
            }
            Message::LeaveDrained(id, _) => {
                if let Some(next_dest) = self.engine.finish_leave_drain(&id, true) {
                    return Task::done(Message::JoinUrl(format!("{next_dest:?}")));
                }
            }
            Message::ToggleMute => {
                if let Some(call) = &mut self.call {
                    call.muted = !call.muted;
                    if let Some(sess) = self.engine.session_mut(&call.active_session_id) {
                        let _ = sess.set_microphone(!call.muted);
                    }
                    if let Some(jitsi) = &call.jitsi {
                        jitsi.set_microphone(!call.muted);
                    }
                    #[cfg(feature = "livekit-webrtc")]
                    if let Some(holder) = &call.livekit {
                        if let Ok(guard) = holder.0.lock() {
                            if let Some(sess) = guard.as_ref() {
                                let _ = sess.set_microphone(!call.muted);
                            }
                        }
                    }
                }
            }
            Message::ToggleCamera => {
                if let Some(call) = &mut self.call {
                    call.camera_on = !call.camera_on;
                    if let Some(sess) = self.engine.session_mut(&call.active_session_id) {
                        let _ = sess.set_camera(call.camera_on);
                    }
                }
            }
            Message::ToggleScreenShare => {
                if let Some(call) = &mut self.call {
                    call.screen_share_on = !call.screen_share_on;
                    if let Some(sess) = self.engine.session_mut(&call.active_session_id) {
                        let _ = sess.set_screen_share(call.screen_share_on);
                    }
                }
            }
            Message::TogglePresenter => {
                self.presenter.enabled = !self.presenter.enabled;
            }
            Message::SelectPresenterLayout(layout) => {
                self.presenter.layout = layout;
            }
            Message::PresenterAddDemoStroke => {
                self.presenter.add_stroke(InkStroke {
                    points: vec![(0.2, 0.2), (0.35, 0.4), (0.55, 0.35), (0.75, 0.6)],
                    color: [239, 68, 68, 255],
                    thickness: 3.0,
                });
            }
            Message::PresenterUndo => {
                self.presenter.undo();
            }
            Message::PresenterRedo => {
                self.presenter.redo();
            }
            Message::PresenterClearInk => {
                self.presenter.clear_ink();
            }
            Message::CaptureSnapshot(pid) => {
                if let Some((w, h, _rgba)) = self.snapshots.snapshot_rgba(&pid) {
                    self.show_toast(format!("Raw frame snapshot captured ({w}x{h})"));
                } else {
                    self.show_toast("No decoded frame available for snapshot");
                }
            }
            Message::NextGalleryPage => {
                if let Some(call) = &mut self.call {
                    let max_page = call.participants.len().saturating_sub(1) / GALLERY_PAGE_SIZE;
                    if call.gallery_page < max_page {
                        call.gallery_page += 1;
                    }
                }
            }
            Message::PrevGalleryPage => {
                if let Some(call) = &mut self.call {
                    call.gallery_page = call.gallery_page.saturating_sub(1);
                }
            }
            Message::PinParticipant(pid) => {
                if let Some(call) = &mut self.call {
                    call.focused_participant = pid;
                }
            }
            Message::ChatDraftChanged(val) => {
                self.input_focused = true;
                if let Some(call) = &mut self.call {
                    call.chat_draft = val;
                }
            }
            Message::SendChat => {
                self.input_focused = false;
                if let Some(call) = &mut self.call {
                    let txt = call.chat_draft.trim().to_string();
                    if !txt.is_empty() {
                        if let Some(jitsi) = call.jitsi.clone() {
                            call.chat_draft.clear();
                            return Task::perform(
                                async move { jitsi.send_chat_message(&txt).await.map(|_| ()) },
                                Message::JitsiActionDone,
                            );
                        }
                        if let Some(sess) = self.engine.session_mut(&call.active_session_id) {
                            match sess.send_chat(&txt) {
                                Ok(()) => {
                                    call.chat_messages.push((self.display_name.clone(), txt));
                                    call.chat_draft.clear();
                                }
                                Err(e) => self.show_toast(format!("Chat error: {e}")),
                            }
                        }
                    }
                }
            }
            Message::SendReaction(reaction) => {
                let emoji = match reaction {
                    MeetingReaction::Heart => "❤️",
                    MeetingReaction::Like => "👍",
                    MeetingReaction::Smile => "😄",
                    MeetingReaction::Applause => "👏",
                    MeetingReaction::Fire => "🔥",
                    MeetingReaction::Wave => "👋",
                    MeetingReaction::Handshake => "🤝",
                    MeetingReaction::Thanks => "🙏",
                    MeetingReaction::Thinking => "🤔",
                    MeetingReaction::Sad => "😢",
                    MeetingReaction::Dislike => "👎",
                    MeetingReaction::Surprise => "😮",
                };
                if let Some(jitsi) = self.call.as_ref().and_then(|c| c.jitsi.clone()) {
                    return Task::perform(
                        async move { jitsi.send_reaction(emoji).await },
                        Message::JitsiActionDone,
                    );
                }
                self.show_toast(format!("Reaction sent: {:?}", reaction));
            }
            Message::NoteBodyChanged(md) => {
                self.input_focused = true;
                self.note_markdown = md;
            }
            Message::ToggleNotePreview => {
                self.note_preview_mode = !self.note_preview_mode;
            }
            Message::SaveCurrentNote => {
                if let (Some(store), Some(sid)) = (&mut self.store, &self.note_session_id) {
                    match store.save_note(sid, &self.note_markdown, Utc::now().timestamp()) {
                        Ok(rec) => {
                            self.history = store.list_history_summaries(40).unwrap_or_default();
                            self.show_toast(format!(
                                "{} (rev {})",
                                strings(self.locale).saved_on_device,
                                rec.revision
                            ));
                        }
                        Err(e) => self.show_toast(format!("Note save failed: {e}")),
                    }
                }
            }
            Message::ExportNoteMarkdown => {
                let export_path = self.data_dir.join("Exports").join("meeting-note.md");
                if rocknroll_library::obsidian::atomic_write(
                    &export_path,
                    self.note_markdown.as_bytes(),
                )
                .is_ok()
                {
                    self.show_toast(format!("Exported to {}", export_path.display()));
                }
            }
            Message::RunObsidianSync => {
                if let Some(store) = &self.store {
                    let vault = if self.obsidian_vault_dir.trim().is_empty() {
                        self.data_dir.join("ObsidianVault")
                    } else {
                        PathBuf::from(self.obsidian_vault_dir.trim())
                    };
                    let backups = self.data_dir.join("MeetingLibrary").join("ExportBackups");
                    if let Some(sid) = &self.note_session_id {
                        match store.export_session_to_obsidian(sid, &vault, &backups) {
                            Ok(path) => {
                                let _exporter = ObsidianExporter::new(&vault, &backups);
                                let _ = ExportMode::MeetingFile;
                                self.obsidian_conflict_banner = None;
                                self.show_toast(format!("Obsidian exported: {path}"));
                            }
                            Err(e) => {
                                self.obsidian_conflict_banner = Some(e.to_string());
                            }
                        }
                    }
                }
            }
            Message::SearchHistoryChanged(q) => {
                self.input_focused = true;
                self.history_query = q.clone();
                if let Some(store) = &self.store {
                    self.history_hits = store.search(&q, 25).unwrap_or_default();
                }
            }
            Message::AssistantRuleChanged(r) => {
                self.input_focused = true;
                self.assistant_extra_rules = r;
            }
            Message::EvaluateAttentionDemo => {
                let cfg = AttentionPromptConfig {
                    participant_name: "RockBot".into(),
                    extra_rules: if self.assistant_extra_rules.trim().is_empty() {
                        Vec::new()
                    } else {
                        vec![self.assistant_extra_rules.clone()]
                    },
                    use_english_pivot: true,
                };
                let _prompt = build_attention_judge_prompt(
                    &cfg,
                    &["Alex: RockBot, please summarize next steps now.".to_string()],
                );
                self.last_judge_decision = Some(parse_judge_response(
                    r#"{"verdict":"NOW","reason":"User asked RockBot to summarize now."}"#,
                ));
            }
            Message::DownloadModel(model_id) => {
                self.model_download_status = format!("Downloading & SHA-256 verifying {model_id}…");
                let root = models_root(&self.data_dir);
                let id_for_cb = model_id.clone();
                return Task::perform(
                    async move {
                        download_and_verify_model(&root, &model_id)
                            .await
                            .map_err(|e| e.to_string())
                    },
                    move |res| Message::ModelDownloaded(id_for_cb.clone(), res),
                );
            }
            Message::ModelDownloaded(model_id, Ok(path)) => {
                self.model_download_status =
                    format!("Verified {model_id} at {}", path.display());
                self.show_toast(format!("Model {model_id} verified"));
            }
            Message::ModelDownloaded(model_id, Err(e)) => {
                self.model_download_status = format!("{model_id}: {e}");
                self.show_toast(format!("Model error: {e}"));
            }
            Message::SelectLocale(loc) => {
                self.locale = loc;
            }
            Message::SelectUpdateChannel(ch) => {
                self.update_channel = ch;
            }
            Message::CheckUpdates => {
                self.update_status = format!("Checking {} …", self.update_channel.feed_url());
                let ch = self.update_channel;
                return Task::perform(check_updates_combined(ch), Message::UpdateChecked);
            }
            Message::UpdateChecked(Ok(rep)) => {
                let target_ver = rep
                    .target_version
                    .as_deref()
                    .unwrap_or("unknown");
                if let Some(vp) = rep.velopack_available {
                    self.update_status = format!(
                        "Update available: v{vp} (signed v{target_ver}, sha256={}…)",
                        &rep.latest_sha256[..12.min(rep.latest_sha256.len())]
                    );
                } else {
                    self.update_status = format!(
                        "Up to date (channel {} signed v{target_ver})",
                        rep.channel
                    );
                }
            }
            Message::UpdateChecked(Err(e)) => {
                self.update_status = format!("Update check status: {e}");
            }
            Message::RunSelfIntegration => match perform_user_integration(true) {
                Ok(rep) => {
                    self.needs_integration = false;
                    self.integration_status =
                        format!("Installed {}", rep.desktop_file_path.display());
                    self.show_toast("Desktop & conferenceguest:// handler installed");
                }
                Err(e) => self.show_toast(format!("Integration error: {e}")),
            },
            Message::InstallHidUdevRule => {
                let args = pkexec_install_udev_rule_args();
                self.show_toast(format!("HID udev helper prepared ({} args)", args.len()));
            }
            Message::RunSyncCycle => {
                let replica_dir = self.data_dir.join("SyncReplica");
                let session = CloudZoneSession {
                    account: "linux-local".into(),
                    generation: "1".into(),
                };
                let rec = SyncZoneRecord {
                    record_name: "heartbeat".into(),
                    updated_at_ms: Utc::now().timestamp_millis(),
                    payload: serde_json::json!({"ok": true}),
                };
                match run_folder_sync_bounded(
                    &replica_dir,
                    "local-passphrase",
                    SyncZoneKind::Library,
                    &session,
                    vec![rec],
                    5000,
                    self.call.is_some(),
                ) {
                    Ok(SyncPolicyOutcome::Completed {
                        uploaded,
                        downloaded,
                    }) => {
                        self.sync_status =
                            format!("Synced cleanly (up={uploaded}, down={downloaded})");
                    }
                    Ok(SyncPolicyOutcome::DeferredDuringCall) => {
                        self.sync_status = "Deferred during active call".into();
                    }
                    Ok(other) => {
                        self.sync_status = format!("Sync status: {other:?}");
                    }
                    Err(e) => {
                        self.sync_status = format!("Sync error: {e}");
                    }
                }
            }
            Message::OpenPipWindow => {
                if self.pip_window.is_none() {
                    let (pip_id, task) = window::open(window::Settings {
                        size: Size::new(340.0, 210.0),
                        decorations: false,
                        resizable: true,
                        level: window::Level::AlwaysOnTop,
                        exit_on_close_request: false,
                        ..Default::default()
                    });
                    self.pip_window = Some(pip_id);
                    return task.map(Message::WindowOpened);
                }
            }
            Message::ClosePipWindow => {
                if let Some(pip) = self.pip_window.take() {
                    return window::close(pip);
                }
            }
            Message::WindowCloseRequested(wid) => {
                if self.pip_window == Some(wid) {
                    self.pip_window = None;
                    return window::close(wid);
                }
                if wid == self.main_window {
                    if self.call.is_some() {
                        match self.hardware.compositor.active_call_close_action {
                            WindowCloseAction::HideToTrayAndReleaseVideo => {
                                self.show_toast("Minimized to tray while call remains active");
                                return window::minimize(wid, true);
                            }
                            WindowCloseAction::MinimizeAndRaisePipAndReleaseVideo => {
                                self.show_toast(
                                    "No system tray: minimized window & opened Floating PiP",
                                );
                                return Task::batch([
                                    window::minimize(wid, true),
                                    Task::done(Message::OpenPipWindow),
                                ]);
                            }
                        }
                    }
                    return iced::exit();
                }
            }
            Message::WindowOpened(_) => {}
            Message::HardwareProbed(hw) => {
                self.hardware = hw;
            }
            Message::OpenExternalUrl(u) => {
                return Task::perform(
                    async move {
                        let _ = open_external_url(&u).await;
                    },
                    |_| Message::Tick,
                );
            }
            Message::LinkSupportClicked => {
                self.support_linked = true;
                if let Some(cat) = &self.support_catalog {
                    if let Some(first) = cat.tiers.first() {
                        return Task::done(Message::OpenExternalUrl(first.checkout_url.clone()));
                    }
                }
            }
            Message::KeyPressed(key, mods) => {
                if key == Key::Named(Named::Space) && !self.input_focused {
                    if let Some(call) = &mut self.call {
                        if !call.ptt_active && call.muted {
                            call.ptt_active = true;
                            call.muted = false;
                            if let Some(sess) = self.engine.session_mut(&call.active_session_id) {
                                let _ = sess.set_microphone(true);
                            }
                        }
                    }
                } else if mods.control() && mods.shift() {
                    if let Key::Character(c) = &key {
                        match c.to_ascii_lowercase().as_str() {
                            "m" => return Task::done(Message::ToggleMute),
                            "v" => return Task::done(Message::ToggleCamera),
                            "s" => return Task::done(Message::ToggleScreenShare),
                            _ => {}
                        }
                    }
                }
            }
            Message::KeyReleased(key, _) => {
                if key == Key::Named(Named::Space) {
                    if let Some(call) = &mut self.call {
                        if call.ptt_active {
                            call.ptt_active = false;
                            call.muted = true;
                            if let Some(sess) = self.engine.session_mut(&call.active_session_id) {
                                let _ = sess.set_microphone(false);
                            }
                        }
                    }
                }
            }
        }
        Task::none()
    }

    pub fn view(&self, window_id: window::Id) -> Element<'_, Message> {
        if self.pip_window == Some(window_id) {
            return self.view_pip();
        }
        let s = strings(self.locale);
        let sidebar = self.view_sidebar(s);
        let body = match self.active_tab {
            ActiveTab::Home => self.view_home(s),
            ActiveTab::Meeting => self.view_meeting(s),
            ActiveTab::Notes => self.view_notes(s),
            ActiveTab::History => self.view_history(),
            ActiveTab::Assistant => self.view_assistant(),
            ActiveTab::Settings => self.view_settings(),
        };

        let main_row = if self.locale.is_rtl() {
            row![body, vertical_rule(1), sidebar]
        } else {
            row![sidebar, vertical_rule(1), body]
        }
        .spacing(12)
        .height(Length::Fill);

        let mut root_col = column![main_row].spacing(8).padding(12);
        if let Some((msg, _)) = &self.toast {
            root_col = root_col.push(
                container(text(msg).size(13))
                    .padding(8)
                    .width(Length::Fill),
            );
        }
        root_col.into()
    }

    fn setup_call_state(
        &mut self,
        session_id: Uuid,
        room_label: String,
        engine_kind: MeetingEngineKind,
        invitation: String,
    ) {
        let now = Utc::now().timestamp();
        let sid_str = session_id.to_string();
        if let Some(store) = &mut self.store {
            let _ = store.upsert_session(&MeetingSessionRecord {
                session_id: sid_str.clone(),
                title: room_label.clone(),
                invitation: Some(invitation.clone()),
                room_identity: Some(invitation.clone()),
                calendar_series_id: None,
                continuation_id: None,
                started_at: now,
                ended_at: None,
                time_zone_id: "UTC".into(),
                state: "active".into(),
                export_revision: 1,
                created_at: now,
                updated_at: now,
            });
            self.history = store.list_history_summaries(40).unwrap_or_default();
        }
        self.note_session_id = Some(sid_str);

        let participants = vec![
            RosterParticipantInput {
                id: "local-self".into(),
                name: self.display_name.clone(),
                is_local: true,
                speaking: false,
                has_video: false,
                is_sharing: false,
            },
            RosterParticipantInput {
                id: "remote-stage".into(),
                name: "Remote Participant".into(),
                is_local: false,
                speaking: true,
                has_video: true,
                is_sharing: false,
            },
        ];
        let mut cache = RosterOrderCache::default();
        let ordered_ids = cache.order(&participants);

        self.call = Some(CallUiState {
            active_session_id: session_id,
            room_label,
            engine_kind,
            invitation,
            muted: true,
            camera_on: false,
            screen_share_on: false,
            ptt_active: false,
            roster_cache: cache,
            ordered_ids,
            participants,
            gallery_page: 0,
            focused_participant: None,
            chat_messages: Vec::new(),
            chat_draft: String::new(),
            timeline: CatchUpTimeline::default(),
            #[cfg(feature = "livekit-webrtc")]
            livekit: None,
            jitsi: None,
            last_video_seq: 0,
        });
        self.active_tab = ActiveTab::Meeting;
    }

    fn show_toast(&mut self, msg: impl Into<String>) {
        self.toast = Some((msg.into(), Instant::now() + Duration::from_secs(4)));
    }

    fn view_sidebar(&self, s: crate::i18n::Strings) -> Element<'_, Message> {
        let mut col = column![
            text(s.app_title).size(22),
            text("Linux Desktop (GLIBC 2.31 Static)").size(11),
            button("Home")
                .width(Length::Fill)
                .on_press(Message::SelectTab(ActiveTab::Home)),
        ]
        .spacing(8)
        .width(Length::Fixed(190.0));

        if self.call.is_some() {
            col = col.push(
                button("Active Meeting")
                    .width(Length::Fill)
                    .on_press(Message::SelectTab(ActiveTab::Meeting)),
            );
        }
        col = col
            .push(
                button(s.notes_tab)
                    .width(Length::Fill)
                    .on_press(Message::SelectTab(ActiveTab::Notes)),
            )
            .push(
                button(s.history_tab)
                    .width(Length::Fill)
                    .on_press(Message::SelectTab(ActiveTab::History)),
            )
            .push(
                button(s.assistant_tab)
                    .width(Length::Fill)
                    .on_press(Message::SelectTab(ActiveTab::Assistant)),
            )
            .push(
                button(s.settings_tab)
                    .width(Length::Fill)
                    .on_press(Message::SelectTab(ActiveTab::Settings)),
            );

        if self.needs_integration {
            col = col.push(
                button("Integrate Desktop")
                    .width(Length::Fill)
                    .on_press(Message::RunSelfIntegration),
            );
        }

        container(col).padding(8).into()
    }

    fn view_home(&self, s: crate::i18n::Strings) -> Element<'_, Message> {
        let join_row = row![
            text_input(s.join_placeholder, &self.join_input)
                .on_input(Message::JoinInputChanged)
                .on_submit(Message::JoinSubmitted)
                .width(Length::Fill),
            button(s.join_button).on_press(Message::JoinSubmitted),
            button(s.instant_meeting).on_press(Message::StartInstantMeeting),
        ]
        .spacing(8);

        let name_row = row![
            text("Name:").size(14),
            text_input("Guest", &self.display_name)
                .on_input(Message::DisplayNameChanged)
                .width(Length::Fixed(240.0)),
        ]
        .spacing(8)
        .align_y(Alignment::Center);

        let mut recents_col = column![
            text("Recent Rooms (5-Engine Parity: Guest · Rock · Telemost · TrueConf · Jitsi)").size(14)
        ]
        .spacing(6);
        for item in self.recents.items.iter().take(10) {
            let u = item.invitation_url.to_string();
            recents_col = recents_col.push(
                row![
                    text(format!("{} — {}", item.display_title(), item.invitation_url))
                        .size(13)
                        .width(Length::Fill),
                    button("Join").on_press(Message::JoinUrl(u)),
                ]
                .spacing(8)
                .align_y(Alignment::Center),
            );
        }

        let remind = should_show_quiet_support_reminder(7, None, self.support_linked);
        let mut root = column![
            text("Join a Meeting").size(20),
            join_row,
            name_row,
            container(recents_col).padding(10),
        ]
        .spacing(12)
        .width(Length::Fill);

        if remind {
            root = root.push(
                row![
                    text("Support Rock'n'Roll Linux development").size(13),
                    horizontal_space(),
                    button("Link this PC").on_press(Message::LinkSupportClicked),
                ]
                .align_y(Alignment::Center),
            );
        }
        scrollable(root).into()
    }

    fn view_meeting(&self, s: crate::i18n::Strings) -> Element<'_, Message> {
        let Some(call) = &self.call else {
            return column![text("No active meeting. Join from Home.").size(16)].into();
        };

        let sharing_ids: Vec<String> = call
            .participants
            .iter()
            .filter(|p| p.is_sharing && !p.is_local)
            .map(|p| p.id.clone())
            .collect();
        let sub_plan = compute_viewport_subscriptions(
            &call.ordered_ids,
            call.gallery_page * GALLERY_PAGE_SIZE,
            GALLERY_PAGE_SIZE,
            None,
            call.focused_participant.as_deref(),
            &sharing_ids,
        );

        let has_live_backend = {
            #[cfg(feature = "livekit-webrtc")]
            let livekit_active = call.livekit.is_some();
            #[cfg(not(feature = "livekit-webrtc"))]
            let livekit_active = false;
            livekit_active || call.jitsi.is_some()
        };

        let mut gallery = row![].spacing(10);
        for pid in sub_plan
            .subscribed_share_ids
            .iter()
            .chain(sub_plan.subscribed_camera_ids.iter())
        {
            let is_share = sub_plan.subscribed_share_ids.contains(pid);
            let cached_frame = if is_share {
                self.snapshots.latest_frame_for(pid, VideoSourceKind::Screen)
            } else {
                self.snapshots.latest_frame_for(pid, VideoSourceKind::Camera)
            };
            let updating_stale = is_share
                && has_live_backend
                && self
                    .snapshots
                    .latest_frame_age_ms(pid, VideoSourceKind::Screen)
                    .map(|ms| ms > 500)
                    .unwrap_or(false);
            let surface: Element<'_, Message> = if let Some(frame) = cached_frame {
                video_tile_view(&frame, software_render_forced())
            } else if has_live_backend {
                container(text("Waiting for stream…").size(12))
                    .center_x(Length::Fill)
                    .center_y(Length::Fill)
                    .into()
            } else {
                let fallback =
                    DecodedVideoFrame::dummy_color_bars(pid, 320, 180, self.frame_gen);
                video_tile_view(&fallback, software_render_forced())
            };
            let title = if is_share && updating_stale {
                format!("{pid} (Screen · Updating…)")
            } else if is_share {
                format!("{pid} (Screen)")
            } else {
                pid.clone()
            };
            let tile = column![
                container(surface)
                    .width(Length::Fixed(300.0))
                    .height(Length::Fixed(170.0)),
                row![
                    text(title).size(12),
                    horizontal_space(),
                    button("Focus").on_press(Message::PinParticipant(Some(pid.clone()))),
                    button("Snap").on_press(Message::CaptureSnapshot(pid.clone())),
                ]
                .spacing(4),
            ]
            .spacing(4);
            gallery = gallery.push(tile);
        }

        let controls = row![
            button(if call.muted { s.unmute_mic } else { s.mute_mic })
                .on_press(Message::ToggleMute),
            button(if call.camera_on { s.camera_off } else { s.camera_on })
                .on_press(Message::ToggleCamera),
            button(if call.screen_share_on {
                s.stop_share
            } else {
                s.share_screen
            })
            .on_press(Message::ToggleScreenShare),
            button(s.show_pip).on_press(Message::OpenPipWindow),
            button("Presenter").on_press(Message::TogglePresenter),
            horizontal_space(),
            button(s.leave_call).on_press(Message::InstantLeave),
        ]
        .spacing(8)
        .align_y(Alignment::Center);

        let mut chat_col = column![text("Conversation & Catch-Up").size(14)].spacing(4);
        for (sender, body) in call.chat_messages.iter().rev().take(6).rev() {
            chat_col = chat_col.push(text(format!("{sender}: {body}")).size(12));
        }
        chat_col = chat_col.push(
            row![
                text_input("Message room…", &call.chat_draft)
                    .on_input(Message::ChatDraftChanged)
                    .on_submit(Message::SendChat)
                    .width(Length::Fill),
                button("Send").on_press(Message::SendChat),
            ]
            .spacing(6),
        );

        let max_name = MeetingInputPolicy::for_engine(call.engine_kind).maximum_name_scalars;
        let mut col = column![
            text(format!(
                "{} | Engine: {:?} | Name Cap: {} | Renderer: {}",
                call.room_label,
                call.engine_kind,
                max_name,
                if software_render_forced() {
                    "CPU tiny-skia"
                } else {
                    "wgpu/WGSL"
                }
            ))
            .size(13),
            gallery,
            row![
                button("Prev Page").on_press(Message::PrevGalleryPage),
                button("Next Page").on_press(Message::NextGalleryPage),
                button("Clear Focus").on_press(Message::PinParticipant(None)),
                button("Like").on_press(Message::SendReaction(MeetingReaction::Like)),
            ]
            .spacing(6),
            controls,
            chat_col,
        ]
        .spacing(10)
        .width(Length::Fill);

        if self.presenter.enabled {
            col = col.push(
                row![
                    text("Presenter:").size(13),
                    pick_list(
                        &PresenterLayout::ALL[..],
                        Some(self.presenter.layout),
                        Message::SelectPresenterLayout,
                    ),
                    button("Ink Stroke").on_press(Message::PresenterAddDemoStroke),
                    button("Undo").on_press(Message::PresenterUndo),
                    button("Redo").on_press(Message::PresenterRedo),
                    button("Clear Ink").on_press(Message::PresenterClearInk),
                ]
                .spacing(6)
                .align_y(Alignment::Center),
            );
        }

        scrollable(col).into()
    }

    fn view_pip(&self) -> Element<'_, Message> {
        let title = self
            .call
            .as_ref()
            .map(|c| c.room_label.as_str())
            .unwrap_or("Rock'n'Roll PiP");
        let muted = self.call.as_ref().map(|c| c.muted).unwrap_or(true);
        let pip_frame = self
            .call
            .as_ref()
            .and_then(|c| {
                c.participants
                    .iter()
                    .find(|p| p.is_sharing && !p.is_local)
                    .and_then(|p| self.snapshots.latest_frame_for(&p.id, VideoSourceKind::Screen))
                    .or_else(|| {
                        c.focused_participant
                            .as_deref()
                            .and_then(|id| self.snapshots.latest_frame(id))
                    })
                    .or_else(|| {
                        c.participants
                            .iter()
                            .find(|p| !p.is_local)
                            .and_then(|p| self.snapshots.latest_frame(&p.id))
                    })
            })
            .unwrap_or_else(|| {
                DecodedVideoFrame::dummy_color_bars("pip-stage", 280, 140, self.frame_gen)
            });
        column![
            container(video_tile_view(&pip_frame, software_render_forced()))
                .width(Length::Fill)
                .height(Length::Fixed(130.0)),
            row![
                text(title).size(12),
                horizontal_space(),
                button(if muted { "Unmute" } else { "Mute" }).on_press(Message::ToggleMute),
                button("Close").on_press(Message::ClosePipWindow),
            ]
            .spacing(6)
            .padding(6),
        ]
        .into()
    }

    fn view_notes(&self, _s: crate::i18n::Strings) -> Element<'_, Message> {
        let toolbar = row![
            button(if self.note_preview_mode {
                "Edit Markdown"
            } else {
                "Preview GFM"
            })
            .on_press(Message::ToggleNotePreview),
            button("Save Note").on_press(Message::SaveCurrentNote),
            button("Export .md").on_press(Message::ExportNoteMarkdown),
            button("Obsidian Sync").on_press(Message::RunObsidianSync),
        ]
        .spacing(8);

        let content: Element<'_, Message> = if self.note_preview_mode {
            let rendered = render_plain_gfm(&self.note_markdown);
            scrollable(text(rendered).size(14))
                .height(Length::Fill)
                .into()
        } else {
            text_input("Meeting Markdown notes…", &self.note_markdown)
                .on_input(Message::NoteBodyChanged)
                .into()
        };

        let mut col = column![
            text("Meeting Notes & Obsidian Export").size(18),
            toolbar,
            content
        ]
        .spacing(10)
        .width(Length::Fill);
        if let Some(conflict) = &self.obsidian_conflict_banner {
            col = col.push(text(format!("Obsidian conflict: {conflict}")).size(13));
        }
        col.into()
    }

    fn view_history(&self) -> Element<'_, Message> {
        let mut col = column![
            text("Meeting History & Offline Cyrillic-Folded Search").size(18),
            text_input("Search notes & titles…", &self.history_query)
                .on_input(Message::SearchHistoryChanged),
        ]
        .spacing(8)
        .width(Length::Fill);

        if !self.history_hits.is_empty() {
            for hit in &self.history_hits {
                col = col.push(
                    text(format!("[{:?}] {}: {}", hit.kind, hit.title, hit.snippet)).size(13),
                );
            }
        } else {
            for item in &self.history {
                col = col.push(
                    text(format!(
                        "{} (rev {}) — {}",
                        item.title, item.note_revision, item.note_preview
                    ))
                    .size(13),
                );
            }
        }
        scrollable(col).into()
    }

    fn view_assistant(&self) -> Element<'_, Message> {
        let ep = select_ort_execution_provider(&self.data_dir, true, self.hardware.on_battery, true);
        let has_cuda = has_cuda12_pack(&self.data_dir);
        let mut col = column![
            text("Assistant, Local AI & Skills").size(18),
            text(format!(
                "ONNX Runtime EP: {ep:?} | CUDA12 Pack: {} | Battery Pause: {}",
                if has_cuda {
                    "Installed"
                } else {
                    "Optional Download"
                },
                self.hardware.on_battery
            ))
            .size(13),
            text(format!(
                "Voice Worker: {:?} | CDP Browser: {}",
                self.voice_router.preferred_ready_backend(),
                self.hardware
                    .chromium_path
                    .as_ref()
                    .map(|p| p.display().to_string())
                    .unwrap_or_else(|| "Downloadable chromium-headless-shell".into())
            ))
            .size(13),
            text(format!("Pinned ASR/VAD Models ({}):", self.models.len())).size(14),
        ]
        .spacing(8)
        .width(Length::Fill);

        let m_root = models_root(&self.data_dir);
        for m in &self.models {
            let status_label = match model_status(&m_root, m) {
                ModelInstallStatus::Installed => "Installed",
                ModelInstallStatus::Missing => "Not downloaded",
                ModelInstallStatus::Corrupted => "Needs verify/pin",
            };
            col = col.push(
                row![
                    text(format!(
                        "• {} ({}) [{} file(s) · {status_label}]",
                        m.title,
                        m.id,
                        m.files.len()
                    ))
                    .size(12),
                    horizontal_space(),
                    button("Download").on_press(Message::DownloadModel(m.id.clone())),
                ]
                .spacing(8)
                .align_y(Alignment::Center),
            );
        }
        col = col.push(text(format!("Models: {}", self.model_download_status)).size(12));
        col = col.push(
            row![
                text_input("AttentionJudge extraRules…", &self.assistant_extra_rules)
                    .on_input(Message::AssistantRuleChanged)
                    .width(Length::Fill),
                button("Test AttentionJudge").on_press(Message::EvaluateAttentionDemo),
            ]
            .spacing(8),
        );
        if let Some(d) = &self.last_judge_decision {
            col = col.push(text(format!("Verdict: {:?} — {}", d.verdict, d.reason)).size(13));
        }
        col = col.push(text(format!("Loaded Skills: {}", self.skills.len())).size(13));
        scrollable(col).into()
    }

    fn view_settings(&self) -> Element<'_, Message> {
        let audio_devs = self.hardware.audio.inputs.len() + self.hardware.audio.outputs.len();
        let mut col = column![
            text("Linux Settings, Hardware & Updates").size(18),
            row![
                text("Language / Locale:").size(14),
                pick_list(&AppLocale::ALL[..], Some(self.locale), Message::SelectLocale),
                text(format!(
                    "[{}] {}",
                    self.locale.code(),
                    if self.locale.is_rtl() {
                        "RTL Active"
                    } else {
                        "LTR"
                    }
                ))
                .size(12),
            ]
            .spacing(8)
            .align_y(Alignment::Center),
            text(format!(
                "Audio: {:?} ({} endpoints) | V4L2 Cameras: {} | HID Devices: {} | ScreenCast Portal: {}",
                self.hardware.audio.backend,
                audio_devs,
                self.hardware.cameras.len(),
                self.hardware.hid_devices.len(),
                self.hardware.portal_screencast
            ))
            .size(13),
            text(format!(
                "Compositor PiP: {:?} | Close Policy: {:?} | MCP Socket: {}",
                self.hardware.compositor.pip_strategy,
                self.hardware.compositor.active_call_close_action,
                if self.mcp_socket_ready {
                    "Active (0600)"
                } else {
                    "Offline"
                }
            ))
            .size(13),
            row![
                button("Integrate Desktop & URI Handler").on_press(Message::RunSelfIntegration),
                button("Install USB HID udev Rule (pkexec)").on_press(Message::InstallHidUdevRule),
                button("Run E2EE Sync Cycle").on_press(Message::RunSyncCycle),
            ]
            .spacing(8),
            text(format!("Integration: {}", self.integration_status)).size(12),
            text(format!("Sync: {}", self.sync_status)).size(12),
            row![
                toggler(self.update_channel == UpdateChannel::Beta)
                    .label("Beta Update Channel")
                    .on_toggle(|b| {
                        Message::SelectUpdateChannel(if b {
                            UpdateChannel::Beta
                        } else {
                            UpdateChannel::Stable
                        })
                    }),
                button("Check Velopack Updates").on_press(Message::CheckUpdates),
            ]
            .spacing(8)
            .align_y(Alignment::Center),
            text(&self.update_status).size(12),
        ]
        .spacing(10)
        .width(Length::Fill);

        if let Some(cat) = &self.support_catalog {
            col = col.push(
                row![
                    text(format!("Author Support ({} tiers)", cat.tiers.len())).size(13),
                    horizontal_space(),
                    button("Link this PC").on_press(Message::LinkSupportClicked),
                ]
                .align_y(Alignment::Center),
            );
        }
        scrollable(col).into()
    }
}

fn whoami_fallback() -> String {
    std::env::var("USER")
        .or_else(|_| std::env::var("USERNAME"))
        .unwrap_or_else(|_| "Linux Guest".into())
}

fn time_tick_subscription() -> Subscription<Message> {
    iced::time::every(Duration::from_millis(250)).map(|_| Message::Tick)
}

async fn probe_hardware_async(data_dir: PathBuf) -> HardwareStatus {
    let audio = probe_audio_runtime();
    let cameras = enumerate_v4l2_cameras();
    let hid_devices = scan_hid_telephony_devices();
    let portal_screencast = check_screencast_portal_available().await;
    let on_battery = is_on_battery().await;
    let has_tray = probe_status_notifier_watcher().await;
    let is_wayland = std::env::var_os("WAYLAND_DISPLAY").is_some();
    let has_xwayland = std::env::var_os("DISPLAY").is_some();
    let desktop = detect_desktop_environment(
        std::env::var("XDG_CURRENT_DESKTOP").ok().as_deref(),
        is_wayland,
    );
    let compositor =
        compute_compositor_capabilities(is_wayland, has_xwayland, desktop, has_tray);
    let _capture_plan =
        build_echo_free_capture_plan(None, audio.backend == AudioBackendKind::PipeWirePulse);
    let chromium_path = find_installed_chromium(&data_dir).map(|(p, _)| p);
    let _cdp_plan = build_cdp_launch_plan(&data_dir, "https://rock.glowsoft.ru/");
    let _ = LlmProviderKind::OnDeviceLlamaVulkan;
    let _ = MissedReason::AudioInterruption;
    let _ = TranscriptSegment {
        id: "0".into(),
        speaker: Some("test".into()),
        is_own: Some(false),
        speaker_role: None,
        text: "test".into(),
        spoken_at: Some(Utc::now()),
    };
    let _ = send_desktop_notification;

    HardwareStatus {
        audio,
        cameras,
        hid_devices,
        portal_screencast,
        on_battery,
        chromium_path,
        compositor,
    }
}

async fn resolve_join_async(raw: String, display_name: String) -> Result<ResolvedJoin, String> {
    let dest = match JoinDestination::parse(&raw, None) {
        Ok(parsed) => parsed,
        Err(parse_err) => {
            if let Ok(jitsi_target) = JitsiTarget::parse(&raw) {
                let svc = JitsiBootstrapService::new();
                if let Ok(prepared) = svc.prepare(&jitsi_target, &display_name).await {
                    let canonical = prepared.target.invitation_url.to_string();
                    let label = format!("Jitsi: {}", jitsi_target.room_id);
                    return Ok(ResolvedJoin {
                        dest: JoinDestination::Jitsi(jitsi_target),
                        canonical_url: canonical,
                        livekit_creds: None,
                        jitsi_prepared: Some(prepared),
                        label_override: Some(label),
                    });
                }
            }
            return Err(parse_err.to_string());
        }
    };
    let (canonical, creds_opt, label_override) = match &dest {
        JoinDestination::Jam(j) => {
            let service = JamService::new();
            let creds = service
                .join(j, &display_name)
                .await
                .map_err(|e| e.to_string())?;
            let canon = j
                .origin_url
                .join(&format!("/jams/{}", j.jam_id))
                .map(|u| u.to_string())
                .unwrap_or(raw);
            (
                canon,
                Some((creds.server_url, creds.participant_token)),
                None,
            )
        }
        JoinDestination::Guest(target) => {
            if let Ok(jitsi_target) = JitsiTarget::parse(target.invitation_url.as_str()) {
                let svc = JitsiBootstrapService::new();
                if let Ok(prepared) = svc.prepare(&jitsi_target, &display_name).await {
                    let canonical = prepared.target.invitation_url.to_string();
                    let label = format!("Jitsi: {}", jitsi_target.room_id);
                    return Ok(ResolvedJoin {
                        dest: JoinDestination::Jitsi(jitsi_target),
                        canonical_url: canonical,
                        livekit_creds: None,
                        jitsi_prepared: Some(prepared),
                        label_override: Some(label),
                    });
                }
            }
            let inv = rocknroll_domain::GuestInvitation::parse(target.invitation_url.as_str())
                .map_err(|e| e.to_string())?;
            let svc = GuestBootstrapService::new();
            let prepared = svc
                .prepare(&inv, &display_name)
                .await
                .map_err(|e| e.to_string())?;
            svc.verify_connector_handshake(&prepared)
                .await
                .map_err(|e| e.to_string())?;
            let label = match &prepared.room_title {
                Some(t) if !t.trim().is_empty() => t.clone(),
                _ => format!("Guest: {}", prepared.room_id),
            };
            (raw, None, Some(label))
        }
        _ => (raw, None, None),
    };
    Ok(ResolvedJoin {
        dest,
        canonical_url: canonical,
        livekit_creds: creds_opt,
        jitsi_prepared: None,
        label_override,
    })
}

fn render_plain_gfm(markdown: &str) -> String {
    let mut opts = MdOptions::empty();
    opts.insert(MdOptions::ENABLE_STRIKETHROUGH);
    opts.insert(MdOptions::ENABLE_TABLES);
    opts.insert(MdOptions::ENABLE_TASKLISTS);

    let mut out = String::new();
    for ev in MdParser::new_ext(markdown, opts) {
        match ev {
            MdEvent::Text(t) | MdEvent::Code(t) => out.push_str(&t),
            MdEvent::SoftBreak | MdEvent::HardBreak => out.push('\n'),
            MdEvent::Start(Tag::Item) => out.push_str("\n• "),
            MdEvent::End(TagEnd::Heading(_) | TagEnd::Paragraph) => out.push_str("\n\n"),
            MdEvent::TaskListMarker(done) => {
                out.push_str(if done { "[x] " } else { "[ ] " });
            }
            _ => {}
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_gfm_preview_and_locale_rtl_without_panicking() {
        let rendered = render_plain_gfm("# Heading\n\n- [x] Verify Linux\n- [ ] Ship\n");
        assert!(rendered.contains("Heading"));
        assert!(rendered.contains("[x] Verify Linux"));
        assert!(AppLocale::Ar.is_rtl());
        assert!(!AppLocale::En.is_rtl());
    }
}
