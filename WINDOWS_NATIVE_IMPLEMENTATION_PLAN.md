# Rock’n’Roll for Windows & Shared Rust Core — Implementation Plan

Date: 1 December 2026  
Source specification: [`WINDOWS_NATIVE_SPEC.md`](WINDOWS_NATIVE_SPEC.md)  
Target platforms: Windows 10 (2004+, build `19041`) / Windows 11 (`x64` & `arm64`) via WinUI 3 (.NET 8+ / C#) + shared `CoreRust` (`rocknroll-core`, UniFFI) designed for subsequent Linux & Android shells  
Apple boundary: Existing iOS (`RockNRoll/`) and macOS (`NativeMacGuest/`, `ConferenceCore/`, `MeetingEngine/`) Swift codebases remain untouched during Windows v1; cross-platform parity is enforced via shared test fixtures, schemas, and synthetic-peer harnesses.

---

## 1. Delivery Strategy & Phased Stage Table

Deliver full v1 feature parity in **11 sequential/overlapping stages (Stages 0–10)**, starting with the toolchain, UniFFI boundary, and custom patched **`libwebrtc` M157** Windows SDK on day one. Every stage ends with a concrete automated verification gate before moving forward.

| Stage | Deliverable | User-Visible / Engineering Gate | Typical Duration (1–2 senior engineers) |
|---|---|---|---|
| **0** | Monorepo scaffolding, CI (`x64` + `arm64`), UniFFI C# harness, and **custom patched WebRTC M157** Windows SDK (`sdk.lock.json`) | `libwebrtc` M157 builds & passes Windows `audio_device` unit tests; `CoreRust` compiles & roundtrips UniFFI C# calls | 7–10 days |
| **1** | `rocknroll-domain` (porting `ConferenceCore` pure logic + 9 locales) | Cross-language golden fixture suite passes 100% parity against Swift `ConferenceCoreTests` | 6–9 days |
| **2** | `rocknroll-media` + `rocknroll-providers` (`livekit` + `webrtc-sys` with custom M157 + Rock, Guest, Telemost, TrueConf + WASAPI/MF/HID) | Synthetic-peer harness passes muted-start, audio/video loopback, route recovery, HID mute, and Leave across all 4 engines | 12–16 days |
| **3** | `NativeWindowsGuest` WinUI 3 Meeting Shell (Home, deep links, D3D11 `SwapChainPanel` gallery/focus, floating PiP, chat/reactions/catch-up) | End-to-end live join to `rock.glowsoft.ru/jams/test` + Guest/Telemost/TrueConf rooms on `x64` & `arm64` | 10–14 days |
| **4** | Screen/Window Sharing (`Windows.Graphics.Capture` + WASAPI Process Loopback) & Direct2D/D3D11 Presenter Canvas | Share monitor/window + app audio with resize/QP budget; Presenter cutout/card/ink layouts stream cleanly | 8–12 days |
| **5** | `rocknroll-library`: SQLite v7 Store, Markdown Notes Editor, Manual Export & Obsidian Auto-Export Outbox (Modes A/B/C) | Notes autosave, Cyrillic search, crash-safe Obsidian patching & conflict backups pass on Windows | 10–14 days |
| **6** | `rocknroll-ai` Part 1: Local VAD/ASR (`sherpa-onnx` DirectML/CUDA/CPU + GigaAM v3/v4 & Whisper) + On-Device/Cloud Attention Judge (`llama.cpp` GGUF) & Skills | Live transcription + Attention Judge passes `Experiments/AttentionBench` Russian/English threshold | 12–16 days |
| **7** | `rocknroll-ai` Part 2: Isolated `rock-voice-worker.exe` (`VoxCPM2` 4-stage ONNX DirectML/CUDA/CPU) + `SyntheticAudioSource` injection + Realtime voice clients | Cloned voice synthesizes 48 kHz PCM out-of-process, injects into WebRTC, and survives deadline kills cleanly | 10–14 days |
| **8** | Calendar & Reminders (MS Graph, Google, CalDAV/ICS, Toasts), Enterprise Auth (WebView2 SSO, mTLS, `AdditionalRootCA`, Jira), & 28-Tool Native / 7-Tool Offline MCP Server | Calendar toast-to-join, WebView2 Assistant Board/SSO, Jira sync, and `mcp/tests` suite pass over Named Pipe & stdio | 10–14 days |
| **9** | `rocknroll-sync`: Pluggable E2EE `SyncTransport` (Folder/WebDAV/S3) + optional CloudKit Web Services REST adapter | Mac ↔ Windows ↔ iPhone roundtrip passes for favorites, notes 3-way merge, outcomes, and tasks | 8–12 days |
| **10** | Packaging, Authenticode Signing, Velopack Updater (`rock.glowsoft.ru/win/`), Author Support & Full Qualification | Clean Win10/11 `x64`/`arm64` install, delta update, and all 9 spec qualification gates pass | 7–10 days |

*Note:* Stages 4–5 and 8–9 can run in parallel once Stage 2's core media engine and Stage 3's WinUI shell are stable.

---

## 2. Binding Engineering Decisions

### 2.1 Cargo Workspace & UniFFI Boundary (`CoreRust/`)
- **Crate Graph:**
  - `rocknroll-domain`: zero-OS-UI pure Rust (URL/invitation parsing, provider detection, chat/reaction models, 3-way merges, CatchUp timeline, localization, sync DTOs).
  - `rocknroll-library`: `rusqlite` (bundled SQLite with WAL + `synchronous=FULL` + `PRAGMA foreign_keys = ON`), Unicode folding (`unicode-normalization` + `icu_casemap`), Markdown byte-scanner, Obsidian outbox & backup manager.
  - `rocknroll-media`: LiveKit Rust SDK (`livekit`, `webrtc-sys` pointed at `LK_CUSTOM_WEBRTC`), lock-free audio gate bindings, `SyntheticAudioSource` feeder, frame ring-buffers, Presenter compositor data structures.
  - `rocknroll-providers`: `UniversalMeetingEngine`, `RockAdapter`, `GuestAdapter`, `TelemostAdapter`, `TrueConfAdapter`, `reqwest` + `rustls` + `rustls-platform-verifier` + `AdditionalRootCA` + mTLS client identity hooks.
  - `rocknroll-ai`: `sherpa-onnx` C-API wrapper, `llama-cpp-2` (`llama.cpp` bindings), Realtime/Cloud LLM clients (`tokio-tungstenite`), Assistant agent/skill runtime, Named Pipe client for `rock-voice-worker.exe`.
  - `rocknroll-sync`: `SyncTransport` trait, `chacha20poly1305` (XChaCha20-Poly1305) + `argon2` + `hkdf` E2EE envelope codec, Folder/WebDAV/S3 drivers, CloudKit Web Services REST driver, Microsoft Graph / Google / CalDAV / Jira connectors.
  - `rocknroll-mcp`: JSON-RPC `2025-03-26` server implementing the exact `NativeMacGuest/MCP/MCPToolSchemas.swift` / `mcp/CONTRACTS.md` schema validator and 28 native / 7 offline tools.
  - `rocknroll-ffi`: UniFFI facade crate compiling `rocknroll_core.dll` and generating C# bindings via `uniffi-bindgen-cs`.
- **Async & Threading Model:** `CoreRust` owns one multi-threaded `tokio` runtime; UniFFI exposes async methods (`Task<T>` in C#) plus callback interfaces (`Observer` traits marshaled to the WinUI `DispatcherQueue` in C#).
- **High-Bandwidth Media Exception:** Decoded video frames (`I420`/`NV12`/DXGI handle) and raw PCM buffers do **not** copy byte vectors across UniFFI JSON/records on every frame. Instead, `CoreRust` exposes pinned native buffer handles (`FrameLease` / `AudioBufferPtr` + `stride` + `width` + `height` + `color_info`) read directly by a small C++/WinRT or `unsafe` C# D3D11/WASAPI bridge in `NativeWindowsGuest/`.

### 2.2 WinUI 3 Shell (`NativeWindowsGuest/`)
- **Project Type:** Unpackaged or sparse-identity-capable .NET 8/9 WinUI 3 Desktop application (`<WindowsPackageType>None</WindowsPackageType>` for Velopack direct install, with optional MSIX packaging project for future Store builds).
- **App Notifications & Protocol Activation:** Use `Microsoft.Windows.AppNotifications` (explicitly supported for unpackaged WinUI 3 via `AppNotificationManager.Default.Register()` with COM activator CLSID) and HKCU `conferenceguest://` registration routed via single-instance mutex/Named Pipe to the running `App.xaml.cs` instance.
- **Native Graphics Bridge (`NativeWindowsGuest.MediaBridge` C++/WinRT DLL):**
  - Hosts `SwapChainPanel` (`ISwapChainPanelNative`) D3D11 renderers with HLSL `NV12`/`I420` BT.709/BT.601 shaders.
  - Hosts `Windows.Graphics.Capture` (`Direct3D11CaptureFramePool`) + WASAPI Process Loopback (`ActivateAudioInterfaceAsync` with `VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK`).
  - Hosts Media Foundation camera capture (`IMFCaptureEngine`) and WASAPI device/route notifications (`IMMNotificationClient`).
  - Hosts HID Telephony mute sync (`Windows.Devices.HumanInterfaceDevice` + `SetupAPI` fallback for background input).

### 2.3 Windows WebRTC M157 Custom Build (`Experiments/WebRTCM157/win/`)
- **Source Pin:** Exact upstream `branch-heads/8103`, commit `95554e4a0c5c343fdc989387d9d0ce18e2a2294b` (`source.tar.gz` SHA-256 `2a719753e99c2c84f5c8365eccbc6cbe77dd19a8da68ab7758faf56c25309074`).
- **Compiler & Host:** Build on Windows (`clang-cl` bundled with Chromium `depot_tools`, MSVC Windows 11 SDK `10.0.22621+` or `10.0.26100+`) for both `target_cpu="x64"` and `target_cpu="arm64"`.
- **GN Arguments Baseline:**
  ```gn
  target_os = "win"
  target_cpu = "x64" # and separate build with "arm64"
  is_debug = false
  is_clang = true
  rtc_include_tests = true # enabled in test pass for audio_device_unittests
  rtc_use_h264 = true
  ffmpeg_branding = "Chrome"
  proprietary_codecs = true
  use_custom_libcxx = false # required so webrtc-sys / MSVC ABI links cleanly
  ```
- **Patch Migration (`Experiments/WebRTCM157/` → `win/`):**
  - Extract the pure C++ core of `desktop-audio-gate.patch` (`modules/audio_device/audio_device_buffer.{h,cc}` + unit tests) and add `modules/audio_device/win/core_audio_input_win.cc` integration + plain `extern "C"` exports (`webrtc_exports_win.cc`).
  - Extract `synthetic-audio-source.patch`'s pure C++ `SyntheticAudioSource` into `pc/` / `api/` + C++ export for `webrtc-sys`.
  - Port `screen-detail-budget.patch`'s `0.5` bpp/s QP hysteresis logic from `RTCVideoEncoderH264.mm` into the Windows screen encoder (`H264EncoderImpl` / `MediaFoundationVideoEncoder` wrapper).
  - Retain `"WebRTC-IceHandshakeDtls"` field-trial alignment for LiveKit `webrtc-sys`.
- **Packaging:** `Experiments/WebRTCM157/win/rebuild_win_sdk.py` verifies source SHA-256, runs `modules/audio_device` unit tests, verifies exported C++/C symbols with `llvm-nm` / `dumpbin`, writes `build-evidence.json`, and locks `Dependencies/native-windows/sdk.lock.json`.

### 2.4 Shared AI Runtimes
- **ONNX Runtime Pin:** Pin a single `onnxruntime.dll` + `DirectML.dll` release (compatible with both `sherpa-onnx` 2.0.1+ and Rust `ort` 2.x) in `Dependencies/native-windows/onnxruntime.lock.json` so ASR and `rock-voice-worker.exe` do not ship duplicate 100+ MB runtimes.
- **`llama.cpp` Pin:** Pin a specific `llama.cpp` commit via `llama-cpp-2` with Vulkan (primary cross-vendor GPU backend for AMD/Intel/NVIDIA/Qualcomm Adreno) and CPU AVX2/NEON backends, plus optional CUDA build variant.
- **Model Storage:** Store downloaded ASR, GGUF Judge, and VoxCPM2 ONNX models under `%LOCALAPPDATA%\RockNRoll\Models\` with SHA-256 verification before loading (`ListenModels.json` / `VoiceModels.json` / `JudgeModels.json`).

### 2.5 Velopack & `RockServer` Static Routes
- Mirror `RockServer/README.md` and `RockServer/deploy/nginx-rock.conf`'s `/mac/` layout with `/win/`:
  - `/win/stable/releases.win-x64.json`, `/win/stable/releases.win-arm64.json`, `/win/stable/RELEASES` (`no-store`)
  - `/win/beta/releases.win-x64.json`, `/win/beta/releases.win-arm64.json` (`no-store`)
  - `/win/stable/RockNRoll-Setup-win-x64.exe`, `/win/stable/RockNRoll-Setup-win-arm64.exe` (symlinks to `../releases/...`, `no-store`)
  - `/win/beta/RockNRoll-Setup-win-x64.exe`, `/win/beta/RockNRoll-Setup-win-arm64.exe` (`no-store`)
  - `/win/releases/<immutable versioned Setup .exe & .nupkg>` (`Cache-Control: public, max-age=31536000, immutable`)

---

## 3. Proposed Monorepo Directory & Crate Layout

```text
conference-guest-ios/
├── CoreRust/
│   ├── Cargo.toml                         # Workspace root
│   ├── uniffi.toml
│   ├── crates/
│   │   ├── rocknroll-domain/              # Port of ConferenceCore pure types, parsers, merges, l10n
│   │   ├── rocknroll-library/             # SQLite v7 store, note chunks, Obsidian scanner/outbox
│   │   ├── rocknroll-media/               # LiveKit + webrtc-sys (M157), audio gate, Presenter relay
│   │   ├── rocknroll-providers/           # UniversalMeetingEngine, Rock/Guest/Telemost/TrueConf
│   │   ├── rocknroll-ai/                  # sherpa-onnx, llama.cpp, Assistant, Realtime clients
│   │   ├── rocknroll-sync/                # SyncTransport (E2EE Folder/WebDAV/S3, CloudKit REST), Calendar, Jira
│   │   ├── rocknroll-mcp/                 # 28-tool native / 7-tool offline MCP JSON-RPC engine
│   │   └── rocknroll-ffi/                 # UniFFI C# (and future Kotlin/Swift) exports -> rocknroll_core.dll
│   ├── bins/
│   │   ├── rock-voice-worker/             # Out-of-process VoxCPM2 ONNX Runtime binary (.exe)
│   │   └── rocknroll-mcp/                 # Thin stdio <-> Named Pipe / Offline MCP launcher (.exe)
│   └── tests/
│       └── parity-fixtures/               # Golden JSON/SQLite/MCP fixtures exported from Swift tests
├── NativeWindowsGuest/
│   ├── NativeWindowsGuest.sln
│   ├── RockNRoll.WinUI/                   # WinUI 3 (.NET 8 C#) app: Home, Meeting, PiP, Notes, Assistant, Settings
│   ├── RockNRoll.MediaBridge/             # C++/WinRT native bridge: D3D11 SwapChainPanel, WGC, WASAPI, MF, HID
│   ├── RockNRoll.Tests/                   # xUnit / WinAppDriver / UI & bridge tests
│   └── distribution/                      # Velopack pack/sign/publish scripts (mirroring NativeMacGuest/distribution/)
├── Experiments/WebRTCM157/
│   ├── win/                               # Windows GN configs, C++ gate/synthetic/screen patches, rebuild_win_sdk.py
│   └── ...                                # Existing macOS/iOS M157 patches untouched
├── Dependencies/native-windows/
│   ├── README.md                          # Windows SDK & ONNX Runtime setup guide
│   ├── sdk.lock.json                      # Pinned x64 & arm64 M157 WebRTC hashes
│   └── onnxruntime.lock.json              # Pinned ONNX Runtime + DirectML hashes
└── RockServer/deploy/nginx-rock.conf      # Updated (when shipping) with /win/ release locations
```

---

## 4. Detailed Stage-by-Stage Work Breakdown

### Stage 0 — Monorepo Scaffolding, Toolchain & Windows WebRTC M157 SDK
- **Files to create:**
  - `CoreRust/Cargo.toml`, `CoreRust/crates/rocknroll-ffi/`, `NativeWindowsGuest/NativeWindowsGuest.sln`
  - `Experiments/WebRTCM157/win/desktop-audio-gate-win.patch`, `synthetic-audio-source-win.patch`, `screen-detail-budget-win.patch`, `rebuild_win_sdk.py`
  - `Dependencies/native-windows/README.md`, `Dependencies/native-windows/sdk.lock.json`
- **Key tasks:**
  1. Port `Experiments/WebRTCM157/` C++ patches for Windows `clang-cl` (`target_cpu="x64"` and `"arm64"`).
  2. Wire `modules/audio_device/win/core_audio_input_win.cc` into `ApplicationCaptureState` / `SetApplicationCaptureMuted` before `DeliverRecordedData`.
  3. Point LiveKit Rust `webrtc-sys` at the packaged SDK via `LK_CUSTOM_WEBRTC` and verify `cargo test` compiles and links against it.
  4. Configure GitHub Actions / self-hosted Windows runners (`windows-2022` `x64` + `arm64` cross/native) and local Apple Silicon Windows 11 ARM64 VM dev loop.
- **Verification:** `python3 Experiments/WebRTCM157/win/rebuild_win_sdk.py verify` passes; Windows `audio_device_unittests.exe` passes 100%; UniFFI generates `RockNRollCore.cs` and executes a smoke call from C#.

### Stage 1 — `rocknroll-domain` (Porting `ConferenceCore`)
- **Reference Swift sources:**
  - `ConferenceCore/Sources/ConferenceCore/` (`JoinTarget.swift`, `JoinDestination.swift`, `JamTarget.swift`, `TelemostTarget.swift`, `TrueConfTarget.swift`, `ConferenceEndpointResolver.swift`, `MeetingEngineDetector.swift`, `RoomChatPacket.swift`, `MeetingReaction.swift`, `CatchUpTimeline.swift`, `RecentRooms.swift`, `RoomSyncDocument.swift`, `MeetingInputPolicy.swift`, `CallAudioRecoveryGate.swift`, `MeetingSync/*Merge*`, `Localization.swift`).
- **Key tasks:**
  1. Port all pure-Swift domain types, parsers (including `GuestBootstrap.decodeInvitationPassword` XOR/Base64 decoder), URL validation, engine detection, and 3-way merge engines into `rocknroll-domain`.
  2. Export a golden test fixture generator from `swift test --package-path ConferenceCore` into `CoreRust/tests/parity-fixtures/` covering URL edge cases, chat packets, CatchUp intervals, and 3-way merge conflicts.
  3. Load all 9 locale `.strings`/`.stringsdict` catalogs into a unified Rust/WinUI localization bundle.
- **Verification:** `cargo test -p rocknroll-domain` passes all unit tests + 100% golden fixture parity against Swift `ConferenceCoreTests`.

### Stage 2 — `rocknroll-media` + `rocknroll-providers` + Windows Media Bridge
- **Reference Swift sources:**
  - `MeetingEngine/Sources/MeetingEngine/Core/` (`UniversalMeetingEngine.swift`, `MeetingSession.swift`, `MeetingProviderAdapter.swift`)
  - `MeetingEngine/Sources/MeetingEngine/Providers/{Rock,Guest,Telemost,TrueConf}/`
  - `MeetingEngine/Sources/MeetingEngine/Audio/` (`SharedAudioEngine.swift`, `GuestAudioOwnerLease.swift`, `GuestAudioProfile.swift`)
  - `NativeMacGuest/{MacAudioDevices.swift,DesktopHeadsetMute.swift}`
- **Key tasks:**
  1. Implement `RockAdapter` (LiveKit Rust SDK + `JamService`), `GuestAdapter` (HTTPS bootstrap + WebSocket + WebRTC peer), `TelemostAdapter`, and `TrueConfAdapter` in `CoreRust`.
  2. Implement TLS trust (`rustls` + `rustls-platform-verifier` + `AdditionalRootCA` PEM matching `AdditionalRootTrust.swift`).
  3. Build `RockNRoll.MediaBridge` C++/WinRT bridges:
     - WASAPI `IMMDeviceEnumerator` + `IMMNotificationClient` for device selection, hotplug, Bluetooth HFP advisory, and default-route recovery.
     - Media Foundation `IMFCaptureEngine` camera enumerator + frame feeder into `webrtc-sys` video source.
     - HID Telephony Usage Page `0x0B` mute button/LED bidirectional handler.
  4. Wire lock-free `SetApplicationCaptureMuted` + headset-ready gate + late-permission guard + reconnect intent preservation.
- **Verification:** Automated synthetic-peer integration tests (`cargo test -p rocknroll-providers`) verify muted-start zeroed PCM, unmute/mute cycles, automatic vs. explicit reconnect intent, and Leave cleanup across all 4 engines.

### Stage 3 — `NativeWindowsGuest` WinUI 3 Meeting Shell & D3D11 Rendering
- **Reference Swift sources:**
  - `NativeMacGuest/{App.swift,DesktopHomeView.swift,DesktopMeetingView.swift,DesktopMeetingModel.swift,DesktopWorkspace.swift,VideoTile.swift,DesktopDeviceSettings.swift}`
  - `MeetingEngine/Sources/MeetingEngine/Features/{ChatStore.swift,CatchUpStore.swift,MeetingReactionsModel.swift,VideoSubscriptionCoordinator.swift}`
- **Key tasks:**
  1. Implement Home window (join bar, favorites drag-reorder, 10+ recent rooms, deep-link `conferenceguest://` single-instance handler).
  2. Implement `SwapChainPanel` D3D11 YUV (`NV12`/`I420`) renderer in `RockNRoll.MediaBridge` with BT.709 color preservation and off-UI-thread raw-buffer snapshot extraction (`MeetingSnapshotImaging`).
  3. Implement Meeting window: paginated gallery, typed camera/screen-share focus with zoom/pan, viewport-driven video subscription demand, 4s auto-dismissing header notices, Conversation panel (Chat / Transcript / Catch-Up), and `Ctrl+Shift+M/V/S` shortcuts.
  4. Implement Window Close (hide + release video renderers while audio stays live) vs. Leave, plus secondary `AppWindow` (`IsAlwaysOnTop = true`) Floating PiP window.
- **Verification:** Connect live to `https://rock.glowsoft.ru/jams/test` and synthetic 6/12/24-participant D3D11 gallery test; verify snapshot integrity and window-close/PiP lifecycle.

### Stage 4 — Screen/Window Sharing & Direct2D/D3D11 Presenter
- **Reference Swift sources:**
  - `NativeMacGuest/{MacScreenCaptureBridge.h,MacScreenCaptureBridge.m,DesktopShareCapture.swift,DesktopPresenterEditor.swift,DesktopPresenterSession.swift}`
  - `MeetingEngine/Sources/MeetingEngine/Media/{PresenterCompositor.swift,PresenterCanvasEdit.swift,DesktopPresenterRelay.swift}`
- **Key tasks:**
  1. Implement `Windows.Graphics.Capture` monitor/HWND picker + session with dynamic resize handling and window exclusion for Rock’n’Roll floating PiP.
  2. Implement WASAPI Process Loopback audio capture (`AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS`) and mix/publish as shared audio track.
  3. Port Presenter canvas (`cutout`, `card`, `beside`, `instrument` layouts, background image/ink annotations, crop, undo/redo) to Direct2D/D3D11 offscreen texture composition feeding WebRTC outgoing video.
- **Verification:** Resize shared target window mid-call without WebRTC encoder stall; verify crisp text legibility under constrained bitrate (`screen-detail-budget-win.patch`); verify Presenter undo/redo and TrueConf camera-replacement behavior.

### Stage 5 — Durable SQLite Meeting Library, Notes & Obsidian Export
- **Reference Swift sources:**
  - `NativeMacGuest/MeetingLibrary/` (`MeetingLibrarySchema.swift`, `MeetingLibraryStore.swift`, `MeetingLibraryController.swift`, `MeetingNotesController.swift`)
  - `NativeMacGuest/Notes/` (`MeetingNotesEditor.swift`, `MeetingMarkdownPreview.swift`, `MeetingNotesView.swift`)
  - `NativeMacGuest/Obsidian/` (`ObsidianExportWorker.swift`, `ObsidianFileWriter.swift`, `ObsidianConflictsView.swift`)
- **Key tasks:**
  1. Implement `rocknroll-library` with exact `MeetingLibrarySchema` v7 DDL, WAL + `synchronous = FULL`, Unicode-folded `title_folded` and `note_chunks.text_folded`.
  2. Implement WinUI Markdown Notes editor (per-session draft/cursor/scroll state, sandboxed CommonMark/GFM preview via `pulldown-cmark`).
  3. Implement Manual Markdown Export (single meeting, batch folder, monthly/combined worklog) via `FolderPicker` / `FileSavePicker`.
  4. Implement Obsidian Export Worker (Modes A/B/C), byte-oriented Markdown scanner, persistent `export_outbox` with Windows file-lock backoff, conflict detection, and `%LOCALAPPDATA%\RockNRoll\MeetingLibrary\ExportBackups` (20 backups / 30 days).
- **Verification:** Port all 36 acceptance scenarios from `ROCKNROLL_NOTES_OBSIDIAN_IMPLEMENTATION_PLAN.md` into `rocknroll-library` integration tests, including simulated sharing-violation file locks (`ERROR_SHARING_VIOLATION`) and crash-recovery restarts.

### Stage 6 — Local VAD/ASR (`sherpa-onnx`) & Attention Judge (`llama.cpp`)
- **Reference Swift sources:**
  - `Dependencies/SherpaOnnxKit/`, `NativeMacGuest/Attention/` (`ListenModels.json`, `LocalTranscription.swift`, `AttentionCoordinator.swift`, `AttentionJudge.swift`, `OnDeviceJudge.swift`, `AssistantAgent/*`, `ExpertEvaluationEngine.swift`)
- **Key tasks:**
  1. Package pinned `onnxruntime.dll` + `DirectML.dll` (`Dependencies/native-windows/onnxruntime.lock.json`) and bind `sherpa-onnx` C-API in `rocknroll-ai`.
  2. Export GigaAM v4 checkpoints to quantized ONNX (`gigaam-v4-onnx-int8`) and verify SHA-256 download/caching alongside `silero-vad`, `gigaam-v3-rnnt-punct`, `gigaam-v3-e2e-ctc`, and `whisper-large-v3-turbo`.
  3. Integrate `llama.cpp` (`Vulkan` / `CUDA` / `CPU`) for on-device `AttentionJudge`, `ReplyWriter`, `MomentSummarizer`, `MeetingOutcomeWriter`, and `AssistantCommandInterpreter`, preserving `extraRules` and English-pivot handling.
  4. Port cloud LLM providers (`ProviderModelCatalog`), `AssistantAgentRuntime`, `Skills/*.md` + `Presets/` filesystem watcher (`notify` crate), and battery-pause (`GetSystemPowerStatus`).
- **Verification:** Run `Experiments/AttentionBench` (`ru_scenarios` + English suite) against `llama.cpp` GGUF candidates; verify `sherpa-onnx` real-time factor `< 0.3x` on DirectML & CPU.

### Stage 7 — Isolated `rock-voice-worker.exe` (`VoxCPM2`) & Realtime Voice
- **Reference Swift sources:**
  - `NativeMacGuest/Attention/{ClonedVoiceBackendRouter.swift,ClonedVoiceEngine.swift,ClonedVoiceWire.swift,VoiceStorage.swift,ProcessMemoryProbe.swift}`
  - `NativeMacGuest/Attention/VoxCPM2/VoxCPM2.swift`, `NativeMacGuest/VoiceGPUWorker/Main.swift`
  - `ConferenceCore/Sources/ConferenceCore/Realtime/` (`OpenAIRealtimeClient.swift`, `GeminiLiveClient.swift`, `YandexRealtimeClient.swift`, `RealtimeVoiceRouter.swift`)
- **Key tasks:**
  1. Export `VoxCPM2` 4-stage pipeline to ONNX + verify against Mac reference WAV outputs; build `rock-voice-worker.exe` using `ort` (DirectML / CUDA / CPU) over binary length-prefixed Named Pipe inside a Windows Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`).
  2. Port `ClonedVoiceBackendRouter` state machine (readiness, cancellation, deadline termination, memory probe via `GetProcessMemoryInfo`).
  3. Connect `SyntheticAudioSource::DeliverPCM16` to play synthesized 48 kHz mono replies into WebRTC rooms with echo/mute safety.
  4. Port `OpenAIRealtimeClient`, `GeminiLiveClient`, `YandexRealtimeClient`, and `RealtimeVoiceRouter`.
- **Verification:** Stress test synthesis cancellation mid-utterance, simulated worker hang (must kill & recover within deadline), and synthetic-peer verification of transmitted voice-reply RTP frames.

### Stage 8 — Calendar, Enterprise Auth, Jira & 28-Tool Native / 7-Tool Offline MCP Server
- **Reference Swift sources:**
  - `ConferenceCore/Sources/ConferenceCore/{CalendarMeetings.swift,CalendarReminders.swift,ReminderForeground.swift}`
  - `ConferenceCore/Sources/ConferenceCore/SiteAuth/` & `TaskIntelligence/`
  - `NativeMacGuest/MCP/` & `mcp/CONTRACTS.md`
- **Key tasks:**
  1. Implement Microsoft Graph, Google Calendar, and CalDAV/ICS connectors with DPAPI-encrypted OAuth tokens + Windows Toast reminders (`AppNotificationBuilder`) respecting active-call foreground suppression.
  2. Implement Windows Certificate Store (`NCrypt`) mTLS client auth + WebView2 SSO/Jira sign-in + sandboxed Assistant Board WebView2 (`rocknroll_control_board`).
  3. Implement `rocknroll-mcp` server (Protocol `2025-03-26`, 28 Native + 7 Offline tools matching `NativeMacGuest/MCP/MCPToolSchemas.swift` & `mcp/CONTRACTS.md`) over ACL-restricted Named Pipe (`\\.\pipe\rocknroll-mcp-<user-sid>`) and `rocknroll-mcp.exe` stdio bridge, wired to WinUI 3 approval modals.
- **Verification:** Run `mcp/tests` protocol/schema/null/cursor/revision/idempotency suite against `rocknroll-mcp.exe` (both live Named Pipe and Offline fixture modes); test WebView2 board share and Jira search/comment.

### Stage 9 — Cross-Device Sync (`SyncTransport`)
- **Reference Swift sources:**
  - `ConferenceCore/Sources/ConferenceCore/MeetingSync/` (`CloudEnvelopeTransport.swift`, `MeetingWorkspaceSyncDocument.swift`, `CalendarScheduleSyncDocument.swift`, `NoteThreeWayMerger.swift`, `TranscriptMergeEngine.swift`, `OutcomeAndTaskMergeEngine.swift`, `WorkspaceReplicaStore.swift`)
- **Key tasks:**
  1. Implement AEAD (`XChaCha20-Poly1305` + `Argon2id`/`HKDF-SHA256`) envelope framing and Folder / WebDAV / S3 `SyncTransport` drivers in `rocknroll-sync`.
  2. Implement optional CloudKit Web Services REST adapter (Apple ID web auth token → `library`, `transcripts`, `schedule` private zones).
  3. Wire conflict-free merge sync into `NativeWindowsGuest` settings/status UI (deference during active calls, exponential backoff, metered-network awareness).
- **Verification:** Automated Mac ↔ Windows ↔ iPhone sync roundtrip tests (favorites, order, display name, simultaneous note edits triggering 3-way merge, tasks, and outcomes).

### Stage 10 — Packaging, Signing, Velopack Distribution & Qualification
- **Reference sources:**
  - `NativeMacGuest/distribution/`, `NativeMacGuest/AuthorSupport/`, `RockServer/deploy/nginx-rock.conf`, `RockServer/README.md`
- **Key tasks:**
  1. Create `NativeWindowsGuest/distribution/release.py` to build `win-x64` & `win-arm64`, verify WebRTC M157 & ONNX Runtime hashes, Authenticode-sign all binaries, and package with `vpk pack` (Velopack).
  2. Add `/win/` static routes to `RockServer/deploy/nginx-rock.conf` and homepage download links (`RockServer/site-src/`).
  3. Port Author Support (`catalog.json`, Boosty/crypto flows, `Link this PC` claim code verification).
  4. Execute complete Qualification Matrix across clean Windows 10 (`19041+`) and Windows 11 `x64`/`arm64` systems.
- **Verification:** All 9 acceptance gates in `WINDOWS_NATIVE_SPEC.md` §11 signed off with JSON/log evidence under `.build/native-windows-validation/`.

---

## 5. Parity Testing, Qualification Matrix & Risk Register

### 5.1 Cross-Platform Parity Harnesses
1. **Golden Fixture Suite (`CoreRust/tests/parity-fixtures/`):** Export serialized inputs/outputs from Swift `ConferenceCoreTests` and `MeetingLibrary` tests (`JoinTarget`, `GuestInvitation`, `NoteThreeWayMerger`, `MeetingTextNormalization.folded`, `MeetingLibrarySchema` v7 SQLite DBs) and assert byte/semantic equivalence in `cargo test`.
2. **MCP Contract Gate (`mcp/tests/`):** Point existing contract tests at `rocknroll-mcp.exe` so zero drift occurs between macOS and Windows MCP tools.
3. **Synthetic-Peer Media Loopback (Mirror of `Experiments/NativeGuestTests`):** Headless peer joins disposable Rock/Guest rooms to verify zeroed-PCM muted start, non-silent unmuted RTP, video frame delivery, screen-share resize, and `VoxCPM2` voice injection.

### 5.2 Windows-Specific Risk Register & Mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| **`libwebrtc` M157 MSVC/Clang-CL ABI mismatches with Rust `webrtc-sys`** | Build failures or runtime heap corruption | Force `use_custom_libcxx = false`, match CRT (`/MD`), and validate in Stage 0 via `webrtc-sys` link & smoke test before building providers. |
| **Unpackaged WinUI 3 identity limits for `Windows.Graphics.Capture` / Toast notifications** | Toast click activation or WGC failures on Windows 10 | Register COM AppNotification activator + AUMID in `HKCU` on startup (official Windows App SDK unpackaged pattern) and test on clean Windows 10 2004/22H2 VMs early in Stage 3/8. |
| **VRAM contention between D3D11 WebRTC decode, `DirectML` (`sherpa-onnx`/`VoxCPM2`), and `Vulkan` (`llama.cpp`)** | OOM or video stutter on 4–8 GB GPUs | Run `VoxCPM2` in isolated `rock-voice-worker.exe` with strict memory watchdog, enforce mutual exclusion/priority so WebRTC decode + `sherpa-onnx` take precedence over background LLM summarization, and allow one-click CPU fallback in Settings. |
| **Windows file-locking (`ERROR_SHARING_VIOLATION`) in Obsidian / OneDrive vaults** | Lost or failed auto-exports | Keep SQLite as single source of truth; use temp-file + atomic replace (`ReplaceFileW` / `MoveFileExW`) with `export_outbox` exponential retry and pre-write backups outside the vault. |
| **Bluetooth HFP profile drop & WASAPI exclusive-mode hijacking** | Sudden robotic audio or silent mic after device switch | Always open WASAPI shared mode (`AUDCLNT_SHAREMODE_SHARED`), listen to `IMMNotificationClient::OnDefaultDeviceChanged`, and display non-intrusive diagnostic notice when HFP mono mode activates. |
| **Windows SmartScreen warnings on new `.exe` releases** | User friction on download | Sign every binary and Velopack installer with EV Authenticode or Microsoft Trusted Signing from first public beta; serve strictly over HTTPS with published SHA-256 checksums. |

---

## 6. Post-v1 Handoff: Linux, Android & Apple Adoption

Because Stages 1–9 isolate all domain, media signaling, SQLite library, AI orchestration, sync, and MCP logic inside `CoreRust/`:
- **Linux client (`NativeLinuxGuest/`):** Reuse `CoreRust/` with `uniffi-bindgen` (Rust/C++/GTK4 or Qt 6), substituting PipeWire/xdg-desktop-portal (screen share), PulseAudio/PipeWire (audio), Secret Service (secrets), and AppImage/Flatpak.
- **Android client (`NativeAndroidGuest/`):** Reuse `CoreRust/` via UniFFI Kotlin bindings (`cargo-ndk`), substituting Jetpack Compose, `AudioManager`/Oboe, Camera2, `MediaProjection`, Android Keystore, and foreground call service—replacing or unifying the older iOS-only media stack over time.
- **iOS / macOS gradual adoption:** Replace overlapping pure-Swift logic in `ConferenceCore` and `MeetingEngine` module-by-module via UniFFI Swift bindings once `CoreRust/` is battle-tested on Windows.

---

## 7. Snappy UI & Responsiveness Architecture (macOS/iOS Parity)

Across `CoreRust/`, `RockNRoll.MediaBridge/`, and `RockNRoll.WinUI/`:
- **`rocknroll-domain::snappy`:** Implements `RosterOrderCache`, `compute_viewport_subscriptions`, and `DiagnosticRingBuffer`.
- **`rocknroll-providers::engine`:** Implements `departing_sessions`, `start_instant_leave`, `finish_leave_drain`, and `pending_join_after_leave`.
- **`rocknroll-library::store`:** Implements single-query `list_history_summaries`, `get_note`, and atomic `export_session_to_obsidian`.
- **`rocknroll-sync::transport`:** Implements `run_folder_sync_bounded` with `DeferredDuringCall` active-call deference and hard timeouts.
- **`RockNRoll.MediaBridge`:** Runs `D3D11VideoRenderer` destruction asynchronously on `VideoSinkQueue` (`rnr_renderer_destroy_async`) and queries WASAPI/WGC/HID/power off the UI thread.
- **`RockNRoll.WinUI`:** Activates `MainWindow` before HKCU/notification setup, isolates sidebar navigation from live call ticks, runs 2-click Instant Meeting + 4s auto-copied toast, and debounces SQLite note writes off the UI thread.
