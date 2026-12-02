mod app;
mod author_support;
mod i18n;
mod instance;
mod presenter;
mod self_integrate;
mod updater;
mod video_widget;

use app::RockLinuxApp;
use rocknroll_ai::{
    build_attention_judge_prompt, download_and_verify_model, models_root, parse_judge_response,
    pinned_listen_models, verify_ai_runtimes_lock_json, AttentionPromptConfig, JudgeVerdict,
};
use rocknroll_domain::JoinDestination;
use rocknroll_library::{resolve_data_dir_from_args, MeetingLibraryStore, MeetingSessionRecord};
use rocknroll_linux_platform::{
    enumerate_v4l2_cameras, probe_audio_runtime, scan_hid_telephony_devices,
};
use rocknroll_mcp::{McpProfile, McpServer};
use rocknroll_providers::GuestBootstrapService;
use std::path::PathBuf;
use velopack::VelopackApp;

fn print_version() {
    let arch = if cfg!(target_arch = "aarch64") {
        "aarch64"
    } else {
        "x86_64"
    };
    println!("rocknroll {} ({arch}-linux-gnu)", env!("CARGO_PKG_VERSION"));
}

fn run_self_check(data_dir: PathBuf, live_smoke_url: Option<String>) -> i32 {
    #[cfg(feature = "livekit-webrtc")]
    rocknroll_media::native_webrtc_gate::set_native_capture_muted(true);

    let db_path = data_dir.join("MeetingLibrary").join("self-check.sqlite3");
    let mut store = match MeetingLibraryStore::open(&db_path) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("self-check store open failed: {e}");
            return 1;
        }
    };

    let now = chrono::Utc::now().timestamp();
    let _ = store.upsert_session(&MeetingSessionRecord {
        session_id: "self-check-session".into(),
        title: "Linux Self Check Meeting".into(),
        invitation: Some("https://rock.glowsoft.ru/jams/test".into()),
        room_identity: Some("test".into()),
        calendar_series_id: None,
        continuation_id: None,
        started_at: now,
        ended_at: None,
        time_zone_id: "UTC".into(),
        state: "completed".into(),
        export_revision: 1,
        created_at: now,
        updated_at: now,
    });
    let _ = store.save_note("self-check-session", "# Проверка Linux\n\nOK", now);
    let hits = store.search("проверка", 5).unwrap_or_default();
    if hits.is_empty() {
        eprintln!("self-check cyrillic folded search failed");
        return 1;
    }

    let mut mcp = McpServer::new(McpProfile::Native, store);
    let init_resp = mcp.handle_json_rpc(r#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#);
    if init_resp.is_none() {
        eprintln!("self-check mcp initialize returned empty");
        return 1;
    }

    let dest = JoinDestination::parse("https://rock.glowsoft.ru/jams/test", None);
    if dest.is_err() {
        eprintln!("self-check Jam URL parse failed");
        return 1;
    }

    let audio = probe_audio_runtime();
    let cameras = enumerate_v4l2_cameras();
    let hid = scan_hid_telephony_devices();
    let models = pinned_listen_models();
    let _prompt = build_attention_judge_prompt(
        &AttentionPromptConfig {
            participant_name: "RockBot".into(),
            extra_rules: Vec::new(),
            use_english_pivot: false,
        },
        &["ping".to_string()],
    );
    let decision = parse_judge_response(r#"{"verdict":"NOW","reason":"Direct call."}"#);
    if decision.verdict != JudgeVerdict::Now {
        eprintln!("self-check AttentionJudge parse failed");
        return 1;
    }

    let frame = video_widget::DecodedVideoFrame::dummy_color_bars("self-check", 32, 18, 1);
    let rgba = frame.to_rgba8();
    if rgba.len() != 32 * 18 * 4 {
        eprintln!("self-check software YUV conversion size mismatch");
        return 1;
    }
    let nv12 = video_widget::DecodedVideoFrame::dummy_nv12("self-check-nv12", 16, 16, 2);
    if nv12.to_rgba8().len() != 16 * 16 * 4 {
        eprintln!("self-check NV12 conversion size mismatch");
        return 1;
    }

    let pres = presenter::PresenterState::default().compose_i420(64, 36);
    if pres.width != 64 || pres.height != 36 {
        eprintln!("self-check presenter output dimensions mismatch");
        return 1;
    }

    let lock_ok = verify_ai_runtimes_lock_json(include_str!(
        "../../../Dependencies/native-linux/ai-runtimes.lock.json"
    ))
    .is_ok();
    if !lock_ok {
        eprintln!("self-check ai-runtimes.lock.json validation failed");
        return 1;
    }

    let mut live_smoke_ok = None;
    if let Some(url) = live_smoke_url {
        live_smoke_ok = Some(run_live_smoke(&url));
        if live_smoke_ok == Some(false) {
            return 1;
        }
    }

    let locale = i18n::AppLocale::from_env();
    let report = serde_json::json!({
        "ok": true,
        "version": env!("CARGO_PKG_VERSION"),
        "arch": std::env::consts::ARCH,
        "locale": locale.code(),
        "webrtcEnabled": rocknroll_media::is_livekit_webrtc_enabled(),
        "softwareRenderForced": video_widget::software_render_forced(),
        "audioBackend": format!("{:?}", audio.backend),
        "v4l2CameraCount": cameras.len(),
        "hidDeviceCount": hid.len(),
        "pinnedModelsCount": models.len(),
        "aiRuntimesLockValid": lock_ok,
        "liveSmokePassed": live_smoke_ok,
    });
    println!("{report}");
    0
}

fn run_live_smoke(url: &str) -> bool {
    let Ok(dest) = JoinDestination::parse(url, None) else {
        eprintln!("live-smoke could not parse destination: {url}");
        return false;
    };
    let Ok(rt) = tokio::runtime::Runtime::new() else {
        return false;
    };
    rt.block_on(async {
        match dest {
            JoinDestination::Guest(target) => {
                let Ok(inv) = rocknroll_domain::GuestInvitation::parse(target.invitation_url.as_str()) else {
                    eprintln!("Invalid guest invitation URL: {}", target.invitation_url);
                    return false;
                };
                let svc = GuestBootstrapService::new();
                let prepared = match svc.prepare(&inv, "LinuxSmokeBot").await {
                    Ok(p) => p,
                    Err(e) => {
                        eprintln!("Guest preconnect failed: {e}");
                        return false;
                    }
                };
                if let Err(e) = svc.verify_connector_handshake(&prepared).await {
                    eprintln!("Guest WebSocket handshake failed: {e}");
                    return false;
                }
                #[cfg(feature = "livekit-webrtc")]
                let muted = rocknroll_media::native_webrtc_gate::is_native_capture_muted();
                #[cfg(not(feature = "livekit-webrtc"))]
                let muted = true;
                eprintln!(
                    "Guest live smoke ok: room_id={} server={} connector_host={:?} title={:?}",
                    prepared.room_id,
                    prepared.server_url,
                    prepared.connector_url.host_str(),
                    prepared.room_title
                );
                muted
            }
            JoinDestination::Jam(target) => {
                #[cfg(feature = "livekit-webrtc")]
                {
                    let Ok(creds) = rocknroll_providers::JamService::new()
                        .join(&target, "LinuxSmokeBot")
                        .await
                    else {
                        eprintln!("Jam join failed for {}", target.invitation_url);
                        return false;
                    };
                    match rocknroll_providers::LiveKitRockSession::connect(
                        &creds.server_url,
                        &creds.participant_token,
                    )
                    .await
                    {
                        Ok(sess) => {
                            let connected = sess.snapshot().connected;
                            let muted =
                                rocknroll_media::native_webrtc_gate::is_native_capture_muted();
                            sess.disconnect().await;
                            connected && muted
                        }
                        Err(e) => {
                            eprintln!("LiveKit smoke connect error: {e}");
                            false
                        }
                    }
                }
                #[cfg(not(feature = "livekit-webrtc"))]
                {
                    let _ = target;
                    eprintln!("Jam live-smoke requested without livekit-webrtc feature");
                    false
                }
            }
            other => {
                eprintln!("Unsupported live-smoke engine: {:?}", other.engine_kind());
                false
            }
        }
    })
}

fn run_check_update_cli(channel_raw: &str) -> i32 {
    let channel = if channel_raw.eq_ignore_ascii_case("beta") {
        updater::UpdateChannel::Beta
    } else {
        updater::UpdateChannel::Stable
    };
    let Ok(rt) = tokio::runtime::Runtime::new() else {
        return 1;
    };
    match rt.block_on(updater::check_updates_combined(channel)) {
        Ok(report) => {
            println!("{}", serde_json::json!(report));
            0
        }
        Err(e) => {
            eprintln!("check-update failed: {e}");
            1
        }
    }
}

fn run_download_model_cli(data_dir: PathBuf, model_id: &str) -> i32 {
    let Ok(rt) = tokio::runtime::Runtime::new() else {
        return 1;
    };
    let root = models_root(&data_dir);
    match rt.block_on(download_and_verify_model(&root, model_id)) {
        Ok(path) => {
            println!(
                "{}",
                serde_json::json!({
                    "ok": true,
                    "modelId": model_id,
                    "path": path.display().to_string(),
                })
            );
            0
        }
        Err(e) => {
            eprintln!("download-model failed: {e}");
            1
        }
    }
}

fn has_dri_render_node() -> bool {
    std::fs::read_dir("/dev/dri")
        .ok()
        .map(|entries| {
            entries
                .flatten()
                .any(|e| e.file_name().to_string_lossy().starts_with("renderD"))
        })
        .unwrap_or(false)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();

    // 1. Out-of-process VoxCPM2 voice worker (executes before any GUI/winit/WebRTC init).
    if args.get(1).map(|s| s.as_str()) == Some("--voice-worker") {
        let sock = args.get(2).map(PathBuf::from);
        if let Err(e) = rocknroll_ai::run_unix_socket_voice_worker(sock.as_deref()) {
            eprintln!("voice-worker error: {e}");
            std::process::exit(1);
        }
        return;
    }

    // 2. CLI deterministic diagnostics / desktop integration helpers.
    if args.iter().any(|a| a == "--version" || a == "-V") {
        print_version();
        return;
    }

    let explicit_data_dir = resolve_data_dir_from_args(&args);

    if args.iter().any(|a| a == "--integrate-desktop") {
        match self_integrate::perform_user_integration(true) {
            Ok(rep) => {
                println!(
                    "Integrated desktop file: {}",
                    rep.desktop_file_path.display()
                );
                return;
            }
            Err(e) => {
                eprintln!("integrate-desktop failed: {e}");
                std::process::exit(1);
            }
        }
    }

    if args.iter().any(|a| a == "--self-check") {
        let live_url = args
            .windows(2)
            .find(|w| w[0] == "--live-smoke")
            .map(|w| w[1].clone());
        std::process::exit(run_self_check(explicit_data_dir, live_url));
    }

    if let Some(w) = args.windows(2).find(|w| w[0] == "--check-update") {
        std::process::exit(run_check_update_cli(&w[1]));
    }

    if let Some(w) = args.windows(2).find(|w| w[0] == "--download-model") {
        std::process::exit(run_download_model_cli(explicit_data_dir, &w[1]));
    }

    // 3. Velopack install/update hooks (only active inside packaged AppImage/Velopack runs).
    if std::env::var_os("APPIMAGE").is_some()
        || args.iter().any(|a| a.starts_with("--veloapp-"))
    {
        VelopackApp::build().run();
    }

    // 4. Single-instance handoff (forwarding conferenceguest:// or HTTPS URLs via 0600 socket).
    let pending_url = instance::extract_cli_invitation();
    if instance::try_forward_to_running_instance(pending_url.as_deref()).unwrap_or(false) {
        return;
    }

    // Ensure WebRTC capture gate defaults muted prior to UI launch.
    #[cfg(feature = "livekit-webrtc")]
    rocknroll_media::native_webrtc_gate::set_native_capture_muted(true);

    // Select pure-CPU tiny-skia automatically when forced or when no DRI GPU render node exists.
    if (video_widget::software_render_forced() || !has_dri_render_node())
        && std::env::var_os("ICED_BACKEND").is_none()
    {
        std::env::set_var("ICED_BACKEND", "tiny-skia");
    }

    // 5. Frame-1 iced daemon (desktop GUI + Multi-window Floating PiP).
    let _ = iced::daemon(
        RockLinuxApp::title,
        RockLinuxApp::update,
        RockLinuxApp::view,
    )
    .subscription(RockLinuxApp::subscription)
    .theme(RockLinuxApp::theme)
    .run_with(move || RockLinuxApp::boot(pending_url.clone(), explicit_data_dir.clone()));
}
