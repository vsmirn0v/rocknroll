# Specification: Native Windows Client and Shared Cross-Platform Core (`Rock’n’Roll for Windows`)

Date: 1 December 2026.

## 1. Goal & Non-Goals

Build **Rock’n’Roll for Windows**, a native Windows desktop application delivering full feature parity with **Rock’n’Roll for Mac** (`NativeMacGuest`) from v1, backed by a new shared Rust core (`CoreRust/` / `rocknroll-core`) designed to serve **Windows now** and **Linux + Android** (plus optional gradual adoption on **iOS + macOS**) without duplicating business logic, meeting protocol state machines, sync merge engines, or AI/MCP contracts.

### Mandatory v1 Parity Scope
1. All four native meeting engines without closed-source vendor SDKs: **Guest**, **Rock** (`LiveKit`), **Telemost**, and **TrueConf**.
2. Full Windows-native media pipeline built on **one isolated, custom-patched `libwebrtc` M157** runtime (`x64` and `arm64`): WASAPI audio & route recovery, HID Telephony mute sync, Media Foundation camera capture, Direct3D 11 (`SwapChainPanel`) zero-copy video rendering & raw-buffer snapshots, `Windows.Graphics.Capture` + WASAPI Process Loopback screen/app-audio sharing, Direct2D/D3D11 Presenter canvas, and an always-on-top floating PiP meeting window.
3. Full Desktop Workspace: durable SQLite Meeting Library (`MeetingLibrarySchema` v7 parity), live Markdown Notes editor, manual Markdown export without Obsidian, and automatic one-way Obsidian vault export (Modes A/B/C, persistent outbox, atomic writes, and conflict backups).
4. Local & Cloud AI: local VAD/ASR via `sherpa-onnx` (ONNX Runtime DirectML/CUDA/CPU, including GigaAM v3/v4 and Whisper), embedded on-device Attention Judge / Reply Writer / Summarizer / Outcome Writer via `llama.cpp` (GGUF Vulkan/CUDA/CPU) alongside cloud LLM & Realtime voice clients, Assistant Skills & Role Presets, and out-of-process **VoxCPM2** voice cloning (`rock-voice-worker.exe` via ONNX Runtime DirectML/CUDA/CPU).
5. Calendar & Reminders (Microsoft Graph, Google Calendar, CalDAV/ICS + Windows Toast notifications), Enterprise Auth & Integrations (`AdditionalRootCA`, Windows Certificate Store mTLS, DPAPI/Credential Manager, WebView2 SSO & Jira board/issue sync), and the local MCP server (`NativeMacGuest/MCP/MCPToolSchemas.swift` & `mcp/CONTRACTS.md`: 28 native tools + 7 offline tools, Protocol `2025-03-26`).
6. Cross-device sync via pluggable `SyncTransport` (E2EE user-owned Folder/WebDAV/S3 sync across all platforms + optional CloudKit Web Services REST adapter for iOS/macOS iCloud interop).
7. Direct Windows distribution and auto-update via **Velopack** hosted at `https://rock.glowsoft.ru/win/` (`stable` and `beta` channels) with Authenticode / Microsoft Trusted Signing and Author Support.

### Non-Goals for v1
- Rewriting or replacing the shipping iOS (`RockNRoll/`) or macOS (`NativeMacGuest/`, `ConferenceCore/`, `MeetingEngine/`) Swift apps during Windows v1 development. Shipping Apple apps remain untouched and serve as behavioral and schema references until post-v1 incremental adoption of `CoreRust/`.
- Account creation, room hosting/creation UI, or proprietary server lock-in (Rock’n’Roll remains a guest/participant client and workspace).
- Linux and Android UI shells in v1 (their shared `CoreRust/` engine and UniFFI ABI contract are designed in v1, while UI shells ship after Windows).
- Microsoft Store MSIX submission as a v1 launch blocker (Velopack direct installer is primary; MSIX identity/Store readiness is preserved in design).

---

## 2. Target Environment & Platform Support Matrix

| Dimension | Requirement |
|---|---|
| **Operating Systems** | **Windows 10 version 2004 (Build 19041) or later** and **Windows 11** (`19041` is required for `Windows.Graphics.Capture` border/cursor controls, WASAPI Process Loopback prerequisites, and WinUI 3 Windows App SDK support). |
| **CPU Architectures** | **`x64` (`x86_64`)** and **`ARM64` (`aarch64`)** first-class native builds (enables local ARM64 VM dev/test on Apple Silicon and native Snapdragon X / x64 desktop execution). |
| **UI Framework** | **WinUI 3** (Windows App SDK, .NET 8+ / C#), single-instance per-user desktop app (`%LOCALAPPDATA%\Programs\RockNRoll`) with no admin elevation required for install or updates. |
| **GPU / NPU Acceleration** | **Video:** Direct3D 11 (`SwapChainPanel`), Media Foundation / D3D11VA / NVENC / AMF / QuickSync.<br>**ASR & VoxCPM2 (`ONNX Runtime`):** DirectML (any DX12 GPU/NPU) → CUDA (optional NVIDIA EP) → CPU fallback.<br>**On-Device Judge (`llama.cpp`):** Vulkan (AMD/Intel/NVIDIA/Qualcomm) → CUDA → CPU fallback. |
| **Data Root** | Default `%LOCALAPPDATA%\RockNRoll\` (equivalent to macOS `Application Support`); overridable via `ROCKNROLL_DATA_DIR` or CLI `--data-dir` for isolated tests and offline MCP fixtures. |
| **Protocol / Deep Link** | Registers `conferenceguest://join?url=<percent-encoded HTTPS invitation>` in `HKCU\Software\Classes\conferenceguest` (plus MSIX manifest declaration when packaged). |
| **Supported Locales** | Parity with `project.yml`: `en`, `ru`, `es`, `ar` (RTL layout support), `hi`, `fr`, `de`, `zh-Hans`, `id`. |

---

## 3. System Architecture & Boundary Contracts

All non-UI logic resides in `CoreRust/` (`rocknroll-core`) and crosses into the WinUI 3 shell through generated **UniFFI C# bindings** (`uniffi-bindgen-cs`), plus an explicit **OS Media/Platform Callback Interface** implemented in C#/C++ for Windows-specific hardware APIs.

```text
+-----------------------------------------------------------------------------+
|                    NativeWindowsGuest (WinUI 3 / C# / .NET 8)               |
|  Home · Meeting Window · Floating PiP · Notes Editor · Assistant · Settings |
|  Windows Platform Bridges:                                                  |
|   - D3D11 SwapChainPanel Renderer + Raw Frame Snapshotter                   |
|   - Windows.Graphics.Capture + WASAPI Process Loopback                      |
|   - Media Foundation Camera + WASAPI Route Monitor + HID Telephony Mute     |
|   - WebView2 (SSO / Jira Board) · Windows Cert Store (mTLS) · DPAPI         |
|   - Windows AppNotifications (Toasts) · Velopack Updater                    |
+--------------------------------------+--------------------------------------+
                                       | UniFFI C# ABI + Zero-Copy Frame/PCM Handles
+--------------------------------------v--------------------------------------+
|                          CoreRust (rocknroll-core)                          |
|  rocknroll-domain:    URLs, 4-engine parsers, 3-way merges, CatchUp, Chat,  |
|                       Task/Calendar/Sync models, localization catalog       |
|  rocknroll-providers: UniversalMeetingEngine, Rock/Guest/Telemost/TrueConf  |
|                       state machines, ICE/TLS/AdditionalRootCA policies     |
|  rocknroll-media:     LiveKit Rust SDK + webrtc-sys (custom M157 build),    |
|                       lock-free capture gate, Presenter compositor/relay    |
|  rocknroll-library:   SQLite v7 store, Unicode-folded search, Notes &       |
|                       Obsidian byte-scanner/outbox/backup engine            |
|  rocknroll-ai:        sherpa-onnx (VAD/ASR), llama.cpp (Judge/Writer),      |
|                       Assistant Agent/Skills, Realtime/Cloud LLM routers    |
|  rocknroll-sync:      Pluggable SyncTransport (Folder/WebDAV/S3 E2EE +      |
|                       CloudKit Web Services REST), Calendar & Jira sync     |
|  rocknroll-mcp:       28-tool native / 7-tool offline MCP server (stdio + Pipe)  |
+--------------------------------------+--------------------------------------+
                                       | Local Named Pipe / Binary Framing
+--------------------------------------v--------------------------------------+
|          rock-voice-worker.exe (Out-of-process Rust + ORT VoxCPM2)          |
|  MiniCPM Base + Residual + Patch Encoder + DiT + AudioVAE (48 kHz mono PCM) |
+-----------------------------------------------------------------------------+
```

### Cross-Platform Boundary Rule (5-Platform Reuse)
- **Must live in `CoreRust/`:** All meeting signaling & state machines, invitation/URL parsing, ICE/DNS/TLS policy, SQLite schema/queries, Obsidian Markdown scanner & outbox, 3-way sync merges, E2EE crypto, Calendar/Jira API clients, `sherpa-onnx` & `llama.cpp` orchestration, Assistant agent runtime, and MCP server validation/execution.
- **Must stay in `NativeWindowsGuest/` (or thin OS adapters):** Windowing/PiP (`AppWindow`, `OverlappedPresenter`), D3D11 `SwapChainPanel` surface presentation, `Windows.Graphics.Capture` picker/session, WASAPI device enumeration & process loopback, HID Telephony driver calls, WebView2 hosting, DPAPI/NCrypt keystore, Toast notifications, and Velopack lifecycle.
- **Never duplicate business state in C#:** WinUI 3 ViewModels observe immutable snapshots emitted by `CoreRust/` and dispatch user intents back across UniFFI.

---

## 4. Meeting Engines & Media Requirements

### 4.1 Four Native Engines
`UniversalMeetingEngine` in `CoreRust/` owns concurrent/sequential `MeetingSession` instances across all four engines without browser wrappers or closed-source vendor binaries:
1. **Guest** (`GuestBootstrap`, `GuestTransport`, `GuestSession`, `GuestPeer`, `GuestMeetingFeatures`): HTTPS origin endpoint discovery, room password XOR/Base64 decoding (`GuestBootstrap.swift`), WebSocket signaling, SDP negotiation, anonymous chat, reactions, participant roster, recording/transcript indicators, and screen-share focus.
2. **Rock** (`JamService`, `RockAdapter`): LiveKit Rust SDK connecting to `https://rock.glowsoft.ru/jams/test` (and compatible Rock endpoints) with short-lived room tokens (`RockServer/main.go`), `RoomChatPacket` data-channel chat, reactions, and synthetic demo support.
3. **Telemost** (`TelemostBootstrap`, `TelemostTransport`, `TelemostAdapter`): Native WebRTC transport with incoming audio/video, outgoing camera/mic/screen sharing, read-only anonymous chat, and explicit UI surfacing of provider limits (send disabled, no live transcript).
4. **TrueConf** (`TrueConfBootstrap`, `TrueConfTransport`, `TrueConfAdapter`, `TrueConfRoster`): Native transport supporting composite receive video, presentation track replacing outgoing camera when sharing, and explicit surfacing of unavailable anonymous chat/transcription.

### 4.2 Muted-by-Default, Input Gate & Reconnect Intent
- Every fresh join and every **explicit** user reconnect starts with **microphone OFF and camera OFF**.
- **Automatic network recovery** inside an active session preserves the user’s accepted sending intent (mic/cam/share).
- **Hardware & Lock-Free Mute Gate:** When muted, transmitted microphone PCM is hard-gated to silence inside WebRTC `AudioDeviceBuffer` before encoding/transmission (`SetApplicationCaptureMuted(true)`).
- **Headset-Ready Mode:** When the user enables the explicit headset-ready preference (mirroring Mac `DesktopHeadsetMute`), the input audio device stays warm so HID mute-toggle buttons on USB/Bluetooth headsets remain responsive, while the lock-free capture gate keeps transmitted PCM strictly zeroed until unmuted.
- **Late Permission Guard:** If OS microphone/camera permission resolves after the user muted or clicked Leave, the late callback must **never** re-enable capture.
- **Audio Ownership & Rejoin Guard:** Leaving a room tears down media engines cleanly; if teardown is uncertain or hung past deadline, replacement joins are blocked or forced through process recovery rather than leaving orphan capture streams active.

### 4.3 Windows Audio, HID, Camera & Rendering
- **WASAPI Audio & Route Recovery (`IMMDeviceEnumerator` / `IAudioClient`):**
  - Separate input and output device selection, live device list updates on USB/Bluetooth hotplug, and "Follow System Default" recovery when the active headset unplugs or Windows switches default communication devices.
  - Bluetooth Hands-Free (HFP) vs. A2DP warning/diagnostic notice when a headset forces low-bandwidth bidirectional mode, plus speech vs. music audio profile toggle (echo cancellation / noise suppression / AGC policy mirroring `GuestAudioProfile`).
- **HID Telephony Mute Sync (`Windows.Devices.HumanInterfaceDevice`):**
  - Support USB/wireless speakerphones and headsets implementing HID Usage Page `0x0B` (Telephony Device: `Phone Mute`, `Hook Switch`, `Mute` LED output).
  - Physical headset mute button toggles meeting mute atomically through the capture gate; software mute updates the headset LED.
- **Camera Capture & Video Tiles:**
  - Media Foundation (`IMFMediaSource` / `IMFCaptureEngine`) enumeration, resolution/FPS negotiation (`GuestVideoProfile`), local mirror preview, and optional Windows Studio Effects / virtual background pipeline hook where supported.
  - **D3D11 Zero-Copy Video Rendering:** Decoded WebRTC frames (`NV12`/`I420`/DXGI texture handles) render onto WinUI 3 `SwapChainPanel` tiles using D3D11/HLSL YUV-to-RGB conversion preserving BT.709/sRGB color primaries (matching `docs/color-rendering.md`).
  - **Raw-Buffer Snapshots:** `MeetingSnapshotStore` captures full-resolution decoded frames off the UI thread directly from the sink buffer—never via OS screen pixels—so snapshots contain zero window chrome, speaker badges, or OS overlays.
- **Screen / Window Sharing & Presenter Overlay:**
  - **`Windows.Graphics.Capture`** (`GraphicsCapturePicker` + programmatic monitor/HWND enumeration, excluding Rock’n’Roll’s own PiP/control windows where appropriate) with dynamic window-resize handling and frame-rate/detail budgeting.
  - **System / App Audio Share:** Optional capture via **WASAPI Process Loopback** (`AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS` on Windows 10 2004+/11) when sharing an application or display.
  - **Presenter Canvas:** Direct2D/D3D11 off-screen compositor matching `PresenterCompositor.swift` (`cutout`, `card`, `beside`, `instrument` layouts, background image/ink annotations, placement/crop, undo/redo, and `DesktopPresenterRelay`) feeding a synthetic video source into the active engine.

### 4.4 Desktop Window Lifecycle & Floating PiP
- **Home Window:** Invitation join bar, favorites with drag-reorder, 10+ recent rooms, calendar agenda & reminders, Meeting Library history, Assistant/Tasks, Settings.
- **Meeting Window:** Paginated gallery, typed camera vs. screen-share focus with zoom/pan, View/More inline controls, meeting notices (auto-dismiss after 4s, preserving focus mode), recording/transcription badges, Conversation side panel (Chat / Live Transcript / Catch-Up), and Notes split pane.
- **Window Close vs. Leave:** Closing the meeting window hides it and releases active video renderers (saving GPU/battery) while keeping call audio alive; clicking **Show meeting**, the system tray / taskbar icon, or the floating PiP restores the window and zoom state. Only **Leave** terminates the call.
- **Floating PiP Window:** Secondary WinUI 3 `AppWindow` configured with `OverlappedPresenter` (`IsAlwaysOnTop = true`, compact borderless/mini-chrome) showing the focused remote share or speaker, with mute/leave controls and auto-show on meeting-window minimize/focus-loss (suppressed in audio-only mode).
- **Keyboard Shortcuts:** Space (push-to-talk when enabled), `Ctrl+Shift+M` (Windows equivalent of `Shift-Command-M` mute toggle), `Ctrl+Shift+V` (camera), `Ctrl+Shift+S` (share), `Ctrl+1..3` (workspace panes).

---

## 5. WebRTC M157 Provenance & Patch Contract

All four engines on Windows must link **one isolated, checksum-pinned custom build of `libwebrtc` M157**, matching the Apple M157 baseline in `Experiments/WebRTCM157/README.md`:

- **Pinned Upstream Source:** WebRTC `branch-heads/8103`, commit `95554e4a0c5c343fdc989387d9d0ce18e2a2294b` (`source.tar.gz` SHA-256 `2a719753e99c2c84f5c8365eccbc6cbe77dd19a8da68ab7758faf56c25309074`).
- **Required Cross-Platform & Windows Patches:**
  1. **Namespace / LiveKit Alignment:** Compatible symbols and field trials for the pinned LiveKit Rust SDK (`webrtc-sys`), including `"WebRTC-IceHandshakeDtls"` for WARP SPED support.
  2. **`desktop-audio-gate` (Windows Port):** Port the lock-free atomic state machine (`SetApplicationCaptureMuted`, `ApplicationCaptureState`, `UnmuteApplicationCaptureIfState`) in `modules/audio_device/audio_device_buffer.cc` and wire it into Windows CoreAudio2 capture (`modules/audio_device/win/core_audio_input_win.cc`) plus C/C++ FFI exports (`lk_rtc_set_application_capture_muted`, `lk_rtc_application_capture_state`, `lk_rtc_unmute_application_capture_if_state`) so `CoreRust` gates microphone PCM synchronously without ObjC dependencies.
  3. **`screen-detail-budget` (Windows Port):** Port the `0.5` bits-per-pixel-per-second screen-share QP threshold with 25% hysteresis (`threshold = width * height / 2`) into the Windows Media Foundation / OpenH264 / NVENC screen encoder path so high-DPI text shares remain crisp under constrained bitrates.
  4. **`synthetic-audio-source` (Windows Port):** Export the `SyntheticAudioSource` C++ feeder (`DeliverPCM16`) into `webrtc-sys` for both out-of-process `VoxCPM2` voice injection (`GuestVoiceReply` / `SyntheticVoiceReplyPlayer`) and deterministic synthetic-peer acoustic/media tests.
  5. **Hardware Video Codecs:** Enable Windows Media Foundation / D3D11VA hardware H.264/VP9/AV1 decode & encode with automatic software fallback (OpenH264 / libvpx / libaom) when a driver lacks a profile.
- **Immutable Build Provenance:** Windows `x64` and `arm64` SDK tarballs are locked in `Dependencies/native-windows/sdk.lock.json` with `build-evidence.json` recording GN args, compiler version, patch SHAs, and binary SHA-256 digests. Build scripts must fail closed if the binary hash or required exported symbols do not match.

---

## 6. Desktop Workspace, SQLite Library, Notes & Obsidian Export

### 6.1 Authoritative SQLite Meeting Library (`MeetingLibrarySchema` v7 Parity)
- `CoreRust/` (`rocknroll-library`) owns the SQLite database (`%LOCALAPPDATA%\RockNRoll\MeetingLibrary\library.sqlite3`) using **WAL mode**, `foreign_keys = ON`, `busy_timeout = 5000`, and **`synchronous = FULL`** for committed user edits.
- Schema must maintain table- and column-level parity with `MeetingLibrarySchema.currentVersion = 7` (`NativeMacGuest/MeetingLibrary/MeetingLibrarySchema.swift`):
  - `schema_migrations`, `meeting_sessions`, `meeting_title_overrides`, `meeting_notes`, `meeting_outcomes`, `meeting_outcome_versions`, `meeting_tasks`, `meeting_outcome_task_links`, `personal_task_archive`, `task_reminder_cancellations`, `meeting_outcome_inputs`, `meeting_expert_blocks`, `meeting_role_observations`, `export_destinations`, `export_bindings`, `export_outbox`, `export_initial_state`, `export_deferred`, `export_prepared_writes`, `export_completed_deliveries`, `note_chunks`.
- **Unicode Search Normalization:** Replicate `MeetingTextNormalization.folded(_:)` (case-insensitive + diacritic-insensitive Unicode folding) in `title_folded` and `note_chunks.text_folded` so Cyrillic and multilingual search works offline without SQLite ICU extensions.
- **Session Identity & Revision Rules:** Replicate all binding rules from `ROCKNROLL_NOTES_OBSIDIAN_IMPLEMENTATION_PLAN.md` §2.2–2.4:
  - Session created when meeting opens; transport reconnects retain `session_id`; explicit Leave + rejoin creates a new `session_id`.
  - UTC timestamps + IANA time-zone ID (mapped cleanly from Windows TZ via `iana-time-zone` / ICU) stored per session.
  - Independent `notes.revision`, `outcomes.revision`, and aggregate `meeting_sessions.export_revision`.
  - `"Saved on device"` is shown only after SQLite commit succeeds; disk-full or I/O failure retains the in-memory draft and prompts manual export.

### 6.2 Markdown Notes Editor, Manual Export & Obsidian Integration
- **In-Call & Post-Call Editor:** Live Markdown editing alongside active meetings (preserving cursor, scroll, and draft per parallel session) with live CommonMark/GFM preview (`pulldown-cmark` / WebView-isolated HTML with scripts & remote images disabled).
- **Manual Markdown Export (No Obsidian Required):** Single meeting `.md`, batch folder of `.md` files, or combined/monthly worklog `.md`, with explicit overwrite prompts and partial-failure retry.
- **Automatic Obsidian Vault Export:**
  - User selects any local or network-synced vault folder via Windows FolderPicker (stored as canonical UTF-8 path + volume/folder metadata).
  - Supports **Mode A** (per-meeting file), **Mode B** (worklog — single or monthly, prepend/append, optional daily grouping), and **Mode C** (meeting file + index).
  - **Byte-Oriented Patching & Conflict Protection:** Uses an owned byte-range Markdown scanner (frontmatter, fenced/indented code, blockquotes, ATX headings, managed markers); never round-trips user files through a preview AST. Before modifying any existing shared file, saves a byte-exact backup in `%LOCALAPPDATA%\RockNRoll\MeetingLibrary\ExportBackups` (retaining latest 20 backups per target for ≥30 days). External user edits outside or inside managed blocks trigger explicit conflict resolution rather than silent overwrite.
  - **Windows File-Locking Resilience:** Obsidian or cloud-drive indexers (OneDrive/Dropbox) on Windows briefly hold file handles; `ObsidianFileWriter` performs atomic write-to-temp + replace with bounded backoff retries in the persistent `export_outbox` without blocking the editor.

---

## 7. Local AI: ASR, Attention Judge, Assistant, Skills & Voice Cloning

### 7.1 Local VAD & ASR (`sherpa-onnx` + ONNX Runtime)
- Integrates `sherpa-onnx` (`2.0.1`+ C-API) in `CoreRust/` sharing a single pinned **ONNX Runtime** distribution (`onnxruntime.dll` + DirectML EP, optional CUDA EP).
- Reuses the pinned ONNX model catalog in `NativeMacGuest/Attention/ListenModels.json`:
  - `silero-vad` (`silero_vad.onnx`, MIT)
  - `gigaam-v3-rnnt-punct` (`encoder.int8.onnx`, `decoder.onnx`, `joiner.onnx`, `tokens.txt`)
  - `gigaam-v3-e2e-ctc` (`model.int8.onnx`, `tokens.txt`)
  - `whisper-large-v3-turbo` (`turbo-encoder.int8.onnx`, `turbo-decoder.int8.onnx`, `turbo-tokens.txt`)
  - **GigaAM v4 ONNX:** Add a `gigaam-v4-onnx-int8` entry (exported from the same GigaAM v4 checkpoints used for CoreML on Mac) so Windows/Linux/Android match Mac's v4 Russian/English recognition accuracy without CoreML.
- **Audio Resampling & Mixing:** Captures remote decoded audio (mixed or per-speaker) + optional local mic at 16 kHz mono float32 for VAD/ASR, respecting battery/CPU power-saver throttling (`pause_on_battery` via Windows `GetSystemPowerStatus`).

### 7.2 Attention Judge, Reply Writer, Outcomes & Assistant Skills
- **On-Device Model (`llama.cpp`):** Embeds `llama.cpp` (`Vulkan` / `CUDA` / `CPU`) running user-selectable quantized GGUF models (e.g., Qwen 2.5 / Gemma / Phi / Llama 3.x instruct) to implement the exact contracts of `AttentionJudge`, `ReplyWriter`, `MomentSummarizer`, `MeetingOutcomeWriter`, and `AssistantCommandInterpreter`.
  - Preserves the `OnDeviceJudge.swift` `extraRules` and English-pivot prompt/translation option (validated against `Experiments/AttentionBench` scenarios, targeting ≥90% accuracy with zero missed `"now"` triggers on both Russian and English corpora).
- **Cloud Providers & Realtime Voice:** Full parity with `ProviderModelCatalog.swift` and `ConferenceCore/Realtime/` (`OpenAIRealtimeClient`, `GeminiLiveClient`, `YandexRealtimeClient`, plus OpenAI-compatible/Anthropic/local-Ollama endpoints) with API keys stored in Windows Credential Manager / DPAPI.
- **Assistant Skills, Role Presets & Expert Opinions:** Reads/writes `Skills/*.md`, `Presets/<skill_id>/*.md`, `Knowledge/People.md`, and `TeamContext.md` (with `notify` filesystem watcher replacing Mac's `AssistantSkillFolderWatcher`), executes `ExpertEvaluationEngine`, and enforces native user approval before sending chat, voice replies, or mutating external state.

### 7.3 Isolated Voice Cloning (`rock-voice-worker.exe` + `VoxCPM2`)
- **Out-of-Process Isolation:** Voice synthesis runs in a dedicated child process `rock-voice-worker.exe` communicating with `CoreRust` over a binary length-prefixed Windows Named Pipe (mirroring `ClonedVoiceWire.swift` and `VoiceGPUWorker/`).
- **Runtime:** Built with Rust `ort` (ONNX Runtime) using **DirectML** (default GPU/NPU acceleration across NVIDIA/AMD/Intel/Qualcomm) or **CUDA**, with CPU fallback, sharing the pinned ONNX Runtime DLL shipped for `sherpa-onnx`.
- **4-Stage `VoxCPM2` Pipeline:** Exports/uses ONNX equivalents of the 4 stages in `NativeMacGuest/Attention/VoxCPM2/VoxCPM2.swift` (MiniCPM base LM, residual LM, patch encoder, DiT flow-matching sampler + AudioVAE decoding to 48 kHz mono float32 PCM) plus `VoxVoice` (`clone`, `continuation`, `clone_continuation`) cache keyed by `SHA-256`.
- **Router & Safety Guarantees (`ClonedVoiceBackendRouter` Parity):**
  - Explicit readiness verification before synthesis (`unavailable` / `preparing` / `ready` / `synthesizing`).
  - Per-utterance cancellation & deadline enforcement: if `rock-voice-worker.exe` stalls past deadline or exceeds configured VRAM/RAM ceiling (`GetProcessMemoryInfo`), `CoreRust` terminates the worker process (`TerminateProcess` / Windows Job Object `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) and cleanly reports failure without hanging the meeting audio thread.
  - Synthesized 48 kHz audio is resampled and injected via WebRTC's `SyntheticAudioSource::DeliverPCM16` (or muted locally if cancelled before playback).

---

## 8. Cross-Device Sync (`SyncTransport`)

`CoreRust/` (`rocknroll-sync`) ports the conflict-free merge engines from `ConferenceCore/Sources/ConferenceCore/MeetingSync/` byte-for-byte in semantics:
- `RoomSyncDocument` (favorites, favorite ordering, display name, recent rooms)
- `MeetingWorkspaceSyncDocument` (sessions, notes, outcomes, tasks, expert blocks)
- `CalendarScheduleSyncDocument` (calendar bindings, suppressed items, continuation)
- `NoteThreeWayMerger`, `TranscriptMergeEngine`, `OutcomeAndTaskMergeEngine`, `MeetingTaskDeduplicator`, `CloudKitBackoffGate`

### Pluggable `SyncTransport` Backends
1. **Cross-Platform E2EE Transport *(Primary for Windows / Linux / Android / Apple)*:**
   - Encrypts every sync envelope client-side with **XChaCha20-Poly1305** (authenticated AAD binding zone, record ID, and generation) using a user-held Sync Key / passphrase derived via **Argon2id** + **HKDF-SHA256** (stored locally in DPAPI / Windows Credential Manager, transferable via QR/recovery phrase).
   - Three interchangeable storage drivers implementing `CloudEnvelopeTransport`:
     - **Synced Folder Driver:** Writes atomic chunked envelopes to any user-chosen folder (OneDrive, Dropbox, Syncthing, Nextcloud, Google Drive desktop, NAS share).
     - **WebDAV Driver:** Standard `PROPFIND` / `GET` / `PUT` / `DELETE` over HTTPS (`ETag` / `If-Match` optimistic concurrency).
     - **S3-Compatible Driver:** SigV4 `GET` / `PUT` / `LIST` / `DELETE` against AWS S3, Cloudflare R2, MinIO, or self-hosted S3.
2. **Optional CloudKit Web Services REST Adapter *(iOS / macOS iCloud Interop)*:**
   - Allows Windows (and future Linux/Android) users who already sync iPhone ↔ Mac via iCloud to authenticate with Apple ID (OAuth/CloudKit web auth token via system browser or WebView2) and sync directly against the existing CloudKit private zones (`library`, `transcripts`, `schedule`) using the exact JSON record schema.
3. **Sync Hygiene:** Active meetings defer heavy background sync pushes (`deferredForActiveMeeting`), respect metered/offline network state (`NetworkInformation` / WinHTTP), and enforce exponential backoff on rate limits.

---

## 9. Calendar, Reminders, Enterprise Auth, Jira & Local MCP

### 9.1 Calendar & Meeting Reminders
- **Direct Connectors in `CoreRust/`:**
  - **Microsoft Graph (`Calendars.ReadWrite`):** OAuth2 PKCE + loopback redirect / system browser for Microsoft 365 & Outlook.com accounts.
  - **Google Calendar (`calendar.events`):** OAuth2 PKCE + loopback redirect.
  - **CalDAV & Subscribed `.ics` Feeds:** Standard `REPORT` / `PROPFIND` / `PUT` over HTTPS (Nextcloud, Fastmail, Yandex, iCloud CalDAV with app-specific password, corporate Exchange CalDAV).
- **Invitation Resolution & Reminders:** Reuses `CalendarInvitationContext`, `CalendarMeetings`, `CalendarReminders`, and `ReminderForeground` logic to detect `Guest`, `Rock`, `Telemost`, `TrueConf`, `jcp`, and `jazz` links inside event locations/descriptions, fire Windows Toast reminders (`AppNotificationBuilder`) with one-click Join, and suppress intrusive popups while already connected in an active foreground call.

### 9.2 Enterprise Auth, TLS, mTLS & Jira Integration
- **TLS & Custom Root Trust (`AdditionalRootTrust.swift` parity):** `rustls` configured with `rustls-platform-verifier` (reads Windows Trusted Root Certification Authorities) plus the bundled `AdditionalRootCA` PEM/DER asset, preserving strict hostname verification.
- **mTLS Client Certificates:** Discovers and signs with client certificates in Windows Certificate Store (`MY` / Personal store via `NCrypt` / CryptoAPI) or user-imported PKCS#12 stored encrypted via DPAPI.
- **Interactive SSO & Assistant Board (`WebView2`):** Dedicated sandboxed WebView2 profile (`%LOCALAPPDATA%\RockNRoll\WebView2`) for enterprise guest-portal SSO, cookie/token capture, Jira Web sign-in (`JiraWebSignInSheet`), and the in-app **Assistant Board** (`rocknroll_control_board`: open URL, share to meeting via WGC/WebView2 capture, scroll, filter, click, highlight, inspect, JPEG snapshot).
- **Jira Task Sync:** Ports `JiraTaskConnector`, `JiraBoardWebBridge`, `JiraContactMatcher`, and `WorkspaceTaskSyncController` into `CoreRust/`.

### 9.3 Local MCP Server (`NativeMacGuest/MCP/MCPToolSchemas.swift` & `mcp/CONTRACTS.md` Exact Parity)
- Exposes the full **28 Native tools** (Protocol `2025-03-26`, schema version `0.3.0`) and **7 Offline tools**:
  - `rocknroll_status`, `rocknroll_list_meetings`, `rocknroll_get_meeting`, `rocknroll_get_transcript`, `rocknroll_get_outcome`, `rocknroll_get_notes`, `rocknroll_list_tasks`, `rocknroll_search`, `rocknroll_get_settings`, `rocknroll_control_meeting`, `rocknroll_set_favorite`, `rocknroll_update_task`, `rocknroll_create_task`, `rocknroll_schedule_meeting`, `rocknroll_update_meeting_artifacts`, `rocknroll_list_skills`, `rocknroll_get_skill`, `rocknroll_search_knowledge`, `rocknroll_upsert_skill`, `rocknroll_manage_people`, `rocknroll_control_board`, `rocknroll_join_meetings`, `rocknroll_jira_action`, `rocknroll_list_role_presets`, `rocknroll_list_expert_opinions`, `rocknroll_generate_expert_opinion`, `rocknroll_update_settings`, `rocknroll_run_assistant` (covering the full native catalog and strict parameter/null/date/cursor/revision/idempotency/approval rules).
- **Transports on Windows:**
  1. **Named Pipe IPC** (`\\.\pipe\rocknroll-mcp-<current-user-sid>`, ACL-restricted to the current user SID, enabled via Settings → MCP) for the running WinUI 3 app.
  2. **Standalone stdio Bridge (`rocknroll-mcp.exe`):** Thin binary (used by Codex / Claude Desktop / Cursor) that connects to the live Named Pipe for the Native profile when running, or serves the read-only Offline profile from `%LOCALAPPDATA%\RockNRoll` when the GUI app is closed.
- Every mutating tool (`control_meeting`, `set_favorite`, `update_task`, `create_task`, `schedule_meeting`, `update_meeting_artifacts`, `update_settings`, `run_assistant`, `upsert_skill`, `manage_people`, `control_board`, `join_meetings`, `jira_action`, `generate_expert_opinion`) respects configured scopes, idempotency (`action_id`), optimistic concurrency (`expected_revision`), and native WinUI 3 approval dialogs when required.

---

## 10. Security, Privacy, Localization & Distribution

### 10.1 Security & Privacy Invariants
- **No Invitation Leaks:** Invitation URLs, passwords, and room tokens are **never** passed on child-process command lines (preventing exposure in Process Explorer / WMI) and **never** logged in diagnostic files (`DiagnosticsStore` redacts URLs, secrets, and note/transcript content).
- **No Telemetry:** Zero analytics SDKs; update checks fetch static metadata only without user identifiers.
- **Secret Storage:** OAuth tokens, LLM API keys, E2EE sync keys, and CloudKit session tokens are encrypted at rest via Windows **DPAPI** (`CryptProtectData`) / Windows Credential Manager.
- **Safe Deep Links:** `conferenceguest://` deep links validate URLs strictly (`https` scheme, length ≤ 4096, no userinfo/fragments/control chars) and confirm host selection on ambiguity before dialing.

### 10.2 Packaging, Signing & Auto-Update (`Velopack` on `rock.glowsoft.ru/win/`)
- **Installer & Updater:** Packaged with **Velopack** (`vpk pack`), producing per-user non-admin Setup executables and delta/full `.nupkg` update packages for both `win-x64` and `win-arm64`.
- **Code Signing:** All executables (`RockNRoll.exe`, `rock-voice-worker.exe`, `rocknroll-mcp.exe`, `rocknroll_core.dll`, `WebRTC`/`ONNX Runtime` DLLs, and the Velopack Setup installer) are **Authenticode-signed** (EV/OV certificate or Microsoft Trusted Signing) with RFC 3161 timestamps.
- **Static Update Hosting (`RockServer/deploy/nginx-rock.conf`):** Mirror `/mac/` with `/win/`:
  - `/win/stable/latest.json`, `/win/beta/latest.json` (`no-store`)
  - `/win/stable/releases.win-x64.json`, `/win/stable/releases.win-arm64.json` (and `/win/beta/...`, `no-store`)
  - `/win/stable/RockNRoll-Setup-win-x64.exe`, `/win/stable/RockNRoll-Setup-win-arm64.exe` (channel symlinks, `no-store`)
  - `/win/releases/<immutable versioned Setup & .nupkg>` (`Cache-Control: public, max-age=31536000, immutable`)
- **Author Support:** Port `NativeMacGuest/AuthorSupport/` (`catalog.json`, Boosty links, crypto wallets, `Link this PC` claim verification against `rock.glowsoft.ru/author-support/`, quiet monthly reminder after 7 distinct days of use).

---

## 11. Acceptance Criteria & Qualification Gates

A v1 Windows release candidate passes qualification only when **all** gates below are measured green on both `win-x64` and `win-arm64` hardware/VMs:

1. **WebRTC M157 Provenance & Audio Gate:** SDK hash matches `Dependencies/native-windows/sdk.lock.json`; `audio_device` unit tests pass lock-free mute-gate concurrency checks; muted join emits strictly zeroed RTP audio until explicit unmute; late permission resolution after mute/Leave never opens capture.
2. **4-Engine Live & Synthetic Interop:** Synthetic peer suite verifies join, muted-start, audio/video loopback, screen share + resize, chat, reactions, automatic reconnect media recovery, explicit reconnect reset, and clean Leave teardown across **Guest, Rock, Telemost, and TrueConf** (within each provider's documented anonymous protocol boundaries).
3. **D3D11 Rendering & Snapshot Gate:** Controlled 6 / 12 / 24-participant gallery and screen-share focus sustain target frame cadence with bounded memory/GPU usage on `SwapChainPanel`; raw-buffer snapshots match decoded frame dimensions and contain zero OS chrome.
4. **Audio Route & HID Mute Gate:** Unplugging/switching default Windows audio devices recovers playback/capture automatically; HID Telephony mute button toggles call mute & headset LED in both normal and headset-ready modes.
5. **SQLite Library, Notes & Obsidian Crash-Safety Gate:** All `MeetingLibrarySchema` v7 parity tests pass; Cyrillic Unicode search matches Mac behavior; simulated OneDrive/Obsidian file locks and mid-write restarts recover via `export_outbox` without losing notes or overwriting manual Obsidian edits without backup.
6. **Local AI & Voice Worker Gate:** `sherpa-onnx` passes Silero VAD + GigaAM v3/v4 + Whisper accuracy & battery-pause checks; `llama.cpp` passes `Experiments/AttentionBench` scenarios within latency/accuracy budget; `rock-voice-worker.exe` passes `VoxCPM2` synthesis, cancellation, deadline termination, and memory-cap cleanup without wedging WebRTC audio.
7. **MCP Contract Suite:** All 28 native + 7 offline MCP tools pass `mcp/tests` strict schema, `null`-rejection, RFC 3339 timezone, cursor expiry, revision conflict, idempotency, and approval tests over Named Pipe and `rocknroll-mcp.exe` stdio.
8. **Cross-Device Sync Roundtrip Gate:** E2EE Folder/WebDAV/S3 sync and optional CloudKit REST sync complete Mac ↔ Windows ↔ iPhone roundtrip for favorites, order, display name, notes (3-way merge), outcomes, and tasks without corruption.
9. **Distribution & Update Rollback Gate:** Clean non-admin Velopack install, signed binary verification (`signtool verify /pa`), in-app delta update from `v(N)` to `v(N+1)` on `beta`/`stable` channels, and deep-link `conferenceguest://` cold-start launch all pass on clean Windows 10 (19041+) and Windows 11 machines.

---

## 12. Snappy UI & Responsiveness Architecture (macOS/iOS Parity)

The Windows WinUI 3 + `CoreRust` + `RockNRoll.MediaBridge` stack incorporates the nine latency and responsiveness optimizations established across the latest macOS and iOS builds:

1. **Instant Leave & Non-Blocking Rejoin Queue:** Clicking Leave immediately hides the departing session from visible UI (`departing_sessions`), forces `lk_rtc_set_application_capture_muted(true)` synchronously, closes the PiP window, and drains WebRTC/network teardown asynchronously; any new join started mid-drain is queued automatically (`pending_join_after_leave`).
2. **Immediate Startup Paint & Isolated Navigation Sidebar:** `App.xaml.cs` activates `MainWindow` on frame 1 before registering HKCU deep-link protocol keys or `AppNotificationManager`, and isolates the navigation sidebar so live speaker/call status ticks never rebuild navigation lists mid-click.
3. **Off-UI-Thread Hardware, Power & Media Readiness:** WASAPI device enumeration, WGC capture enumeration, HID headset detection, and `GetSystemPowerStatus` reads execute off the WinUI thread and marshal snapshots back via `DispatcherQueue.TryEnqueue`.
4. **Bounded Sync Timeouts & Active-Call Deference:** `rocknroll-sync` enforces hard deadlines (`timeout_ms`) and short-circuits immediately (`DeferredDuringCall`) while any meeting session is active so call audio and UI never contend with sync I/O.
5. **Off-UI-Thread Video Sink Teardown (`VideoSinkQueue`):** `D3D11VideoRenderer` teardown executes on a dedicated serialized C++ worker thread (`rnr_renderer_destroy_async`) so closing tiles or leaving a room never blocks the UI thread on DXGI/WebRTC locks.
6. **Snapshot Deduplication & Cached Roster Ordering (`RosterOrderCache`):** Participant sorting (`(id, name, is_local)` keys) is cached and skipped when only active-speaker flags change, eliminating per-frame speaker-level list rebuild storms.
7. **Pre-Computed Meeting History Summaries:** `LibraryHandle::list_history_summaries` queries SQLite once (`LEFT JOIN meeting_notes`) with pre-truncated previews (`<= 160` chars) so opening History or clicking sessions avoids per-render Markdown recomputation.
8. **Viewport-Driven Video Subscription Demand & Bounded Diagnostics:** `compute_video_subscriptions` limits active remote video tracks to visible gallery page participants plus focused share/camera targets, and `DiagnosticRingBuffer` bounds diagnostic logs in memory to prevent disk-write storms.
9. **Two-Click Instant Meeting & Auto-Copied Invite Toast:** Creating or joining a meeting supports instant clipboard copy of the invite URL paired with a 4-second auto-dismissing status toast and accessibility feedback.
