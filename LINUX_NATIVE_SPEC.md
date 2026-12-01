# Specification: Native Linux Client and Maximally Static Universal Package (`Rock’n’Roll for Linux`)

Date: 1 December 2026.

## 1. Goal & Non-Goals

Build **Rock’n’Roll for Linux**, a native Linux desktop application delivering full feature parity with **Rock’n’Roll for Mac** (`NativeMacGuest`) and **Rock’n’Roll for Windows** (`NativeWindowsGuest`) from v1, powered directly in-process by the shared Rust core (`CoreRust/` / `rocknroll-core`) and packaged as a **maximally statically linked, universal Linux distribution** that installs, launches, handles `conferenceguest://` links, and auto-updates across mainstream Linux distributions without requiring users to install specific system libraries or matching SONAME versions.

### Mandatory v1 Parity Scope
1. **All Four Native Meeting Engines** without closed-source vendor SDKs or Electron wrappers: **Guest**, **Rock** (`LiveKit`), **Telemost**, and **TrueConf**.
2. **Maximally Static Linux Media & GPU Pipeline** built on **one isolated, checksum-pinned custom `libwebrtc` M157** archive (`x64` and `arm64`): PipeWire/PulseAudio/ALSA audio with live hotplug & route recovery, HID Telephony mute sync (`Usage Page 0x0B` + `XF86AudioMicMute`), direct kernel `V4L2` (+ Portal) camera capture, zero-copy `wgpu` (`Vulkan` / `GLES` / `tiny-skia` CPU fallback) `NV12`/`I420` BT.709 video rendering & raw-buffer snapshots, `xdg-desktop-portal` `ScreenCast` + PipeWire DMA-BUF (with X11 fallback) and echo-free PipeWire desktop audio sharing, `wgpu` Presenter canvas, and compositor-aware always-on-top Floating PiP.
3. **Full Desktop Workspace:** Durable SQLite Meeting Library (`MeetingLibrarySchema` v7 parity), live Markdown Notes editor with native `pulldown-cmark` preview, manual Markdown export without Obsidian, and crash-safe automatic Obsidian vault export (Modes A/B/C, persistent outbox, atomic POSIX rename, and conflict backups).
4. **Zero-CUDA-Hell Local & Cloud AI:** Local VAD/ASR via `sherpa-onnx` (ONNX Runtime WebGPU/Vulkan EP + runtime-dispatched CPU baked in, including Silero VAD, GigaAM v3/v4, and Whisper, plus optional in-app downloadable CUDA 12 EP pack), embedded on-device Attention Judge / Reply Writer / Summarizer / Outcome Writer via `llama.cpp` (`ggml-vulkan` + CPU), Assistant Skills & Role Presets, Cloud & Realtime voice clients, and out-of-process **VoxCPM2** voice cloning spawned from the unified binary (`/proc/self/exe --voice-worker`).
5. **Calendar, Enterprise Auth, WebKit-Free Assistant Board & Local MCP:** Microsoft Graph, Google Calendar, CalDAV/ICS + Desktop Notifications, `rustls` (`AdditionalRootCA` + intermediate-chain resilience + system PEM bundles), PKCS#12 / runtime-`dlopen` PKCS#11 mTLS, Secret Service (`org.freedesktop.secrets`) with encrypted vault fallback, system-browser OAuth/SSO, isolated Chrome DevTools Protocol (`--remote-debugging-pipe`) Assistant Board (`rocknroll_control_board`) with automatic fallback to an on-demand downloadable headless-chromium runtime pack, and the **28 native + 7 offline** MCP server (`mcp/CONTRACTS.md`, Protocol `2025-03-26`).
6. **Cross-Device Sync:** Pluggable `SyncTransport` (E2EE Folder/WebDAV/S3 sync across Linux, Windows, Android, macOS, and iOS + optional CloudKit Web Services REST adapter for iCloud interop).
7. **Mac/Windows-Grade Universal Distribution (`https://rock.glowsoft.ru/linux/`):** Static-runtime `.AppImage` (zero `libfuse2` dependency, `Velopack` binary delta auto-updates, Telegram-style first-run non-root desktop & URI integration) alongside universal zero-dependency `.deb` and `.rpm` packages (`Depends: libc6 (>= 2.31)` / `Requires: glibc >= 2.31` only, bundling USB headset `uaccess` udev rules) and a 1-line user-space `install.sh`, verified with pinned Ed25519 + GPG signatures and Author Support.

### Non-Goals for v1
- Modifying shipping iOS (`RockNRoll/`), macOS (`NativeMacGuest/`), or Windows (`NativeWindowsGuest/`) app targets; `NativeLinuxGuest/` consumes `CoreRust/` crates directly and adds Linux OS adapters cleanly behind `#[cfg(target_os = "linux")]`.
- Linking `GTK4`, `Qt6`, `libwebkit2gtk`, or Electron into the application binary (which would pull 40–70 distro-specific shared libraries and trigger Ubuntu 24.04+ AppArmor user-namespace sandbox failures).
- Static `musl` (`*-unknown-linux-musl`) builds for the desktop GUI (static `musl` cannot `dlopen()` `glibc`-linked host Mesa/NVIDIA Vulkan, VA-API, CUDA, or PipeWire/PulseAudio libraries).
- Flatpak / Snap Store submission as a v1 launch blocker (the static AppDir layout remains trivial to wrap in a Flatpak post-v1 for `musl`/immutable OSes such as Alpine or SteamOS).

---

## 2. Target Environment & Three-Tier Static Linking Contract

### 2.1 Platform Support Matrix

| Dimension | Requirement |
|---|---|
| **Compatibility Baseline** | Any `glibc >= 2.31` Linux distribution (compiled inside a **Debian 11 Bullseye sysroot**, matching Chromium/WebRTC M157): **Ubuntu 20.04 / 22.04 / 24.04 / 26.04+**, **Debian 11 / 12 / 13+**, **Fedora 36–43+**, **Arch / Manjaro / EndeavourOS**, **Linux Mint 20+**, **Pop!_OS**, **openSUSE Leap 15.6+ / Tumbleweed**, **RHEL / AlmaLinux / Rocky Linux 9+**. |
| **CPU Architectures** | **`linux-x64` (`x86_64`)** (baseline `x86-64` codegen with runtime CPUID dispatch for `AVX2` / `FMA` / `AVX-512`) and **`linux-arm64` (`aarch64`)** (baseline `ARMv8.0-A` with runtime `hwcap` `DOTPROD` / `FP16` dispatch, enabling native Apple Silicon Linux VM dev/test, Asahi Linux, Snapdragon, and Raspberry Pi 5). |
| **Display Servers & DEs** | **Wayland** (native primary via pure-Rust Wayland client protocol) and **X11 / XWayland** across GNOME, KDE Plasma, COSMIC, Sway, Hyprland, Cinnamon, XFCE, MATE, and i3. |
| **UI Framework** | Pure-Rust **`iced`** (MIT license; `wgpu` Vulkan → OpenGL ES → `tiny-skia` CPU renderer + `cosmic-text` / `swash` / `fontdb` complex-script shaping + embedded fallback UI & icon fonts). |
| **GPU Acceleration** | **UI & Presenter:** `wgpu` (`libvulkan.so.1` → `libEGL.so.1` → `tiny-skia` CPU).<br>**Video:** VA-API (`libva.so.2`, Intel/AMD) & NVENC/NVDEC (`libcuda.so.1`/`libnvcuvid.so.1`, NVIDIA) lazy-`dlopen`ed with automatic software fallback (`OpenH264`, `libvpx`, `libaom`, `LK_ffmpeg`).<br>**ASR & VoxCPM2 (`ONNX Runtime`):** WebGPU/Vulkan EP + CPU baked in; optional downloadable CUDA 12 EP.<br>**On-Device Judge (`llama.cpp`):** `ggml-vulkan` + CPU fallback. |
| **XDG Paths** | Data/SQLite/Models: `$XDG_DATA_HOME/rocknroll` (`~/.local/share/rocknroll`)<br>Config: `$XDG_CONFIG_HOME/rocknroll` (`~/.config/rocknroll`)<br>Cache: `$XDG_CACHE_HOME/rocknroll` (`~/.cache/rocknroll`)<br>Runtime IPC (`0700`): `$XDG_RUNTIME_DIR/rocknroll` (`/run/user/$UID/rocknroll`)<br>All overridable via `ROCKNROLL_DATA_DIR` or `--data-dir` for isolated tests & offline MCP fixtures. |
| **Protocol / Deep Link** | Registers `x-scheme-handler/conferenceguest` (`conferenceguest://join?url=<percent-encoded HTTPS invitation>`) via `ru.glowsoft.rocknroll.desktop` and routes via single-instance `$XDG_RUNTIME_DIR/rocknroll/instance.sock`. |
| **Supported Locales** | Full parity with `project.yml`: `en`, `ru`, `es`, `ar` (RTL layout & BiDi shaping via `cosmic-text`), `hi`, `fr`, `de`, `zh-Hans`, `id`. |

### 2.2 Strict Three-Tier Hermetic Linking Rule (CI Gate)

Every shipped Linux executable (`rocknroll` and `rocknroll-mcp`) must pass an automated ELF dependency audit (`readelf -d` and `objdump -T`):

1. **Tier 1 — Permitted ELF `DT_NEEDED` Entries (`glibc <= 2.31` ONLY):**
   - `libc.so.6`, `libm.so.6`, `libpthread.so.0`, `libdl.so.2`, `librt.so.1`, and `ld-linux-x86-64.so.2` / `ld-linux-aarch64.so.1`.
   - Zero symbol versions above `GLIBC_2.31` (enforced by linking against the Bullseye sysroot).
2. **Tier 2 — 100% Statically Linked In-Binary Libraries (Zero External SONAMEs):**
   - **C++ Standard Library:** Unified Clang toolchain linking Chromium’s hermetic `libc++.a` + `libc++abi.a` (`std::__Cr`) across `libwebrtc.a`, `webrtc-sys`, `sherpa-onnx`, `onnxruntime`, and `llama.cpp` (eliminating `libstdc++.so.6` / `GLIBCXX_3.4.*` version errors and C++ unwinder collisions).
   - **Media, AI, Storage, Crypto & UI:** `libwebrtc.a` (with `boringssl_prefix_symbols.txt` and `LK_`-prefixed `ffmpeg`, `OpenH264`, `libvpx`, `libaom`, `libyuv`), `libonnxruntime.a` (CPU + Dawn/Vulkan WebGPU EP), `libsherpa-onnx.a`, `libllama.a` + `libggml-vulkan.a`, `sqlite3` (`rusqlite` `bundled`), `rustls` + `ring`, `icu_casemap` + `unicode-normalization` (zero `libicuuc.so`), `iced` + `wgpu` + `tiny-skia` + `cosmic-text` (zero `libgtk`, `libpango`, `libfontconfig`, `libfreetype`).
3. **Tier 3 — Pure-Rust Wire Protocols & Lazy `dlopen` (`Implib.so`) Hardware Adapters:**
   - **Pure-Rust Kernel / Socket Protocols (0 `.so` loaded):** Wayland (`smithay-client-toolkit`), X11 (`x11rb`), D-Bus (`zbus` + `ashpd` portals + `oo7` Secret Service + `ksni` tray + `UPower`), `V4L2` `/dev/video*` ioctls, `/dev/hidraw*` Usage Page `0x0B` mute reports, `inotify` skill watcher, and PEM root CA reader.
   - **Runtime `dlopen` / `Implib.so` Trampolines (Optional at Startup):** `libvulkan.so.1`, `libEGL.so.1`, `libva.so.2`, `libva-drm.so.2`, `libcuda.so.1`, `libnvcuvid.so.1`, `libpipewire-0.3.so.0`, `libpulse.so.0`, `libasound.so.2`, `libdrm.so.2`, `libgbm.so.1`, X11 capture extensions, and optional PKCS#11 modules. Missing libraries degrade gracefully to built-in software/synthetic paths without aborting startup.

---

## 3. System Architecture & Unified Multi-Call Binary

Because `NativeLinuxGuest/` and `CoreRust/` are both pure Rust, the Linux client eliminates the FFI serialization boundary used by C#/Swift/Kotlin shells and compiles into **one unified multi-call static-deps binary (`rocknroll`)** plus a **tiny (~3 MB) standalone fast-start `rocknroll-mcp` bridge**:

```text
+-----------------------------------------------------------------------------+
|            rocknroll (Unified Static-Deps ELF: iced + wgpu + CoreRust)      |
|  UI Shell (iced + cosmic-text + WGSL NV12/I420 BT.709 Video Shader):        |
|   Home · Meeting Window · Floating PiP · Notes Editor · Assistant · Settings|
|  Linux Pure-Rust & dlopen Platform Bridges (rocknroll-linux-platform):      |
|   - Wayland (xx-pip / layer-shell) + XWayland/X11 PiP & Tray-less Guard     |
|   - Portal ScreenCast + PipeWire DMA-BUF + Echo-Free Sink Audio Capture     |
|   - Kernel V4L2 Camera + PipeWire/Pulse/ALSA Route & HFP Monitor            |
|   - /dev/hidraw (0x0B) + XF86AudioMicMute · oo7 Secret Service · Velopack   |
|   - CDP (--remote-debugging-pipe) Assistant Board + Downloadable Browser    |
+--------------------------------------+--------------------------------------+
                                       | Direct In-Process Rust Crate Calls
+--------------------------------------v--------------------------------------+
|                          CoreRust (rocknroll-core)                          |
|  rocknroll-domain · rocknroll-providers · rocknroll-media (WebRTC M157)     |
|  rocknroll-library (SQLite v7 + Obsidian) · rocknroll-ai (sherpa + llama)   |
|  rocknroll-sync (E2EE + CloudKit REST + Calendar/Jira) · rocknroll-mcp      |
+-------------------+--------------------------------------+------------------+
                    | $XDG_RUNTIME_DIR/rocknroll/          | $XDG_RUNTIME_DIR/
                    | voice-worker.sock (0600)             | rocknroll/mcp.sock
+-------------------v--------------------+   +-------------v------------------+
|  /proc/self/exe --voice-worker         |   |  rocknroll-mcp (~3 MB static)  |
|  Isolated child process (PDEATHSIG +   |   |  <5 ms FUSE-free stdio bridge  |
|  RLIMIT_AS): ORT Vulkan/CUDA/CPU       |   |  Live mcp.sock <-> Offline DB  |
|  4-stage VoxCPM2 -> 48 kHz mono PCM    |   +--------------------------------+
+----------------------------------------+
```

### Why Multi-Call `/proc/self/exe --voice-worker` + Standalone `rocknroll-mcp`
- **Zero Duplicate 80 MB AI Runtimes:** When `rocknroll` starts with `--voice-worker` (before initializing `winit`, `wgpu`, or WebRTC), it enters the isolated `VoxCPM2` worker loop directly from the same static ELF image mapped by the kernel page cache, saving ~75–90 MB of duplicate ONNX Runtime + Vulkan code while preserving 100% OS-process crash/OOM/deadline isolation.
- **Sub-5 ms MCP Cold Start:** External MCP clients (Codex, Claude Code, Cursor) invoke `~/.local/bin/rocknroll-mcp` repeatedly over stdio. Shipping `rocknroll-mcp` as a tiny standalone static binary avoids FUSE SquashFS mount overhead when the GUI is closed and survives Velopack AppImage replacements seamlessly.

---

## 4. Meeting Engines, Media Pipeline & Linux Desktop Behavior

### 4.1 Four Native Engines & Capture Safety Invariants
Exact behavioral parity with `WINDOWS_NATIVE_SPEC.md` §4.1–4.2 across **Guest**, **Rock** (`LiveKit`), **Telemost**, and **TrueConf**:
- Fresh joins and explicit user reconnects always start with **microphone OFF and camera OFF**; automatic in-session network recovery preserves accepted media intent.
- Lock-free `SetApplicationCaptureMuted(true)` inside WebRTC `AudioDeviceBuffer` hard-gates microphone PCM to zero before encoding, including in **Headset-Ready Mode**.
- Late OS/Portal permission callbacks arriving after mute or Leave never re-enable capture, and `departing_sessions` queues rapid Leave → Rejoin transitions safely.

### 4.2 Linux Audio, HID Telephony Mute, Camera & `wgpu` Video
- **PipeWire / PulseAudio / ALSA Audio & Route Recovery:**
  - WebRTC’s `AdmProxy` + `LateBindingSymbolTable` dynamically loads `libpulse.so.0` (served by `pipewire-pulse` on modern distros or `pulseaudio` on older ones), falling back to `libasound.so.2` (ALSA) and `SyntheticAudioDevice` if no sound server is running.
  - Subscribes to PulseAudio/PipeWire server events for live USB/Bluetooth hotplug, separate input/output selection, automatic default-route recovery on unplug, speech vs. music profile switching (`GuestAudioProfile`), and **Bluetooth HFP/HSP (`headset-head-unit`) mono quality warning** when a headset drops out of `a2dp-sink`.
- **HID Telephony Mute Sync (`Usage Page 0x0B` + `XF86AudioMicMute`):**
  - Out-of-the-box zero-root mute sync via `XF86AudioMicMute` keybindings and PipeWire/PulseAudio source mute notifications.
  - Direct `/dev/hidraw*` descriptor scan (`Usage Page 0x0B`: `Phone Mute`, `Hook Switch`, `Mute` LED) for bidirectional USB speakerphone/headset physical button & LED sync.
  - Universal `.deb` and `.rpm` packages preinstall `/etc/udev/rules.d/70-rocknroll-hid.rules` granting `TAG+="uaccess"` to logged-in seat users for telephony HID devices; `.AppImage` Settings → Audio offers an optional non-blocking 1-click `pkexec` button to install the same rule if `/dev/hidraw*` lacks write access.
- **Camera Capture (`V4L2` + Portal Fallback) & Zero-Copy `wgpu` Video Rendering:**
  - Enumerates `/dev/video*` capture nodes via kernel `V4L2` ioctls (`VIDIOC_QUERYCAP`, `V4L2_CAP_VIDEO_CAPTURE`, `mmap` / `DMABUF` ringbuffers, decoding `NV12`/`YUYV`/`MJPEG` via static `libyuv`/JPEG), with `org.freedesktop.portal.Camera` (`AccessCamera` → PipeWire fd) fallback when containerized.
  - Decoded WebRTC frames (`I420`/`NV12`/DMA-BUF) upload to `iced` custom `wgpu::Shader` tiles performing WGSL YUV-to-RGB conversion with exact **BT.709/sRGB** color primaries (`docs/color-rendering.md`), falling back automatically to `tiny-skia` CPU blitting if no GPU/Vulkan ICD is available.
  - `MeetingSnapshotStore` extracts full-resolution raw decoded frames off the UI thread with zero window chrome or overlays.

### 4.3 Echo-Free Screen/Window Sharing & `wgpu` Presenter Canvas
- **Screen & Window Capture (`xdg-desktop-portal` + PipeWire DMA-BUF + X11 Fallback):**
  - On Wayland (and portal-capable X11 desktops), invokes `org.freedesktop.portal.ScreenCast` via pure-Rust `zbus`/`ashpd` (`MONITOR | WINDOW` source picker, cursor mode, and `persist_mode` restore tokens) and streams PipeWire `SPA_DATA_DmaBuf` (zero-copy GPU) or `MemFd` buffers into WebRTC `SharedScreenCastStream`, handling live window resizes cleanly.
  - On legacy X11 sessions without a portal daemon, falls back to WebRTC’s `Implib.so` lazy-loaded X11 `DesktopCapturer` (`XComposite` / `XDamage` / `XRandR`), excluding Rock’n’Roll’s Floating PiP window ID.
- **Echo-Free System / App Audio Sharing:**
  - Captures desktop/application audio via PipeWire stream targeting (`stream.capture.sink` / target application `object.serial`) while **explicitly excluding Rock’n’Roll’s own playback client/PID** (or creating an isolated virtual mix sink on older PulseAudio) so remote meeting participants never hear their own voices echoed back.
- **Presenter Canvas:** Off-screen `wgpu` compositor matching `PresenterCompositor.swift` (`cutout`, `card`, `beside`, `instrument` layouts, background image, ink annotations, crop, undo/redo, and `DesktopPresenterRelay`).

### 4.4 Compositor-Aware Floating PiP, Tray-less GNOME Guard & Desktop Integration
- **Floating PiP Cascade (Wayland + XWayland + X11):**
  1. **Native Wayland PiP / Layer-Shell:** Uses `xx-pip-v1` or `zwlr_layer_shell_v1` (` Layer::Overlay` / `Top`) on compositors that support it (KDE Plasma 6, Sway, Hyprland, COSMIC).
  2. **GNOME Wayland Automatic XWayland Fallback:** Because stock GNOME Mutter omits `zwlr_layer_shell_v1` and blocks `xdg_toplevel` always-on-top requests, `NativeLinuxGuest` opens just the compact borderless Floating PiP window via XWayland (`DISPLAY`) with `_NET_WM_STATE_ABOVE | _NET_WM_STATE_STICKY` so PiP stays pinned above all apps out of the box.
  3. **Pure-Wayland Fallback:** If XWayland is disabled entirely, opens a compact `xdg_toplevel` utility window and shows a one-time dismissible tip (`Alt+Space → Always on Top`).
- **Window Close (`X`) vs. Leave (Tray-less GNOME Guard):**
  - Clicking **Leave** is the only action that ends an active call.
  - Clicking the Meeting Window **Close (`X`)** button checks D-Bus for an active `org.freedesktop.StatusNotifierWatcher` (`ksni` tray host):
    - **Tray Host Present** (KDE, Ubuntu GNOME with AppIndicators, Cinnamon, XFCE, Waybar): Hides the Meeting Window to the system tray and detaches active GPU video renderers while keeping call audio alive.
    - **No Tray Host Present** (vanilla Fedora/Arch GNOME): **Minimizes** the Meeting Window (still detaching active GPU video renderers while minimized!) and raises Floating PiP so the user is never stranded in an active call with zero visible UI.
- **Idle Inhibit & Shortcuts:** Holds `org.freedesktop.portal.Inhibit` (`idle`) while a visual meeting window is open; supports `Space` push-to-talk, `Ctrl+Shift+M/V/S`, `Ctrl+1..3`, and registers global mute/PTT via `org.freedesktop.portal.GlobalShortcuts` (with X11 `XGrabKey` fallback).

---

## 5. WebRTC M157 Linux Provenance & Patch Contract (`Experiments/WebRTCM157/linux/`)

All four engines link **one isolated, checksum-pinned custom static build of `libwebrtc.a` M157** (`linux-x64` and `linux-arm64`), locked in `Dependencies/native-linux/sdk.lock.json`:

- **Pinned Upstream Source:** WebRTC `branch-heads/8103`, commit `95554e4a0c5c343fdc989387d9d0ce18e2a2294b` (`source.tar.gz` SHA-256 `2a719753e99c2c84f5c8365eccbc6cbe77dd19a8da68ab7758faf56c25309074`).
- **GN Baseline & Hermetic Toolchain:** Built against `debian_bullseye_{amd64,arm64}-sysroot` (`glibc 2.31`) with `use_custom_libcxx=true`, `rtc_use_pipewire=true`, `rtc_use_x11=true`, `rtc_dlopen_pulse=true`, `rtc_use_h264=true`, `rtc_libvpx_build_vp9=true`, `enable_libaom=true`, `ffmpeg_branding="Chrome"`, `proprietary_codecs=true`, `is_component_build=false`.
- **Required Linux Patch Stack:**
  1. **`desktop-audio-gate-linux.patch`:** Ports the lock-free generation-tagged `AudioDeviceBuffer` / `FineAudioBuffer` capture gate from `Experiments/WebRTCM157/win/desktop-audio-gate-win.patch` with `__attribute__((visibility("default")))` C exports (`lk_rtc_set_application_capture_muted`, `lk_rtc_application_capture_state`, `lk_rtc_unmute_application_capture_if_state`), gating PulseAudio, ALSA, and synthetic capture paths identically.
  2. **`synthetic-audio-source-linux.patch`:** Ports `Experiments/WebRTCM157/win/synthetic-audio-source-win.patch` (`AudioOptions::synthetic_external_source`, `SetUsesExternalAudioSource`) for out-of-process `VoxCPM2` voice injection and deterministic synthetic-peer media tests.
  3. **`screen-detail-budget-linux.patch`:** Ports the `0.5` bits-per-pixel-per-second screen-share QP hysteresis (`threshold = width * height / 2`) into OpenH264 (`h264_encoder_impl.cc`) plus `webrtc-sys`’s Linux VA-API (`src/vaapi/h264_encoder_impl.cpp`) and NVENC (`src/nvidia/h264_encoder_impl.cpp`) wrappers.
  4. **Hermetic Linux Symbol Hygiene (`webrtc-sys/libwebrtc`):** Applies `fix_pipewire_utils_compile.patch`, `fix_desktop_capture_compile.patch`, `disable_crel.patch` (preventing `aarch64` compact-relocation crashes), `disable_sme_for_libyuv.patch` (preventing Apple Silicon / ARMv8 `SIGILL`), `boringssl_prefix_symbols.txt`, `LK_`-prefixed `ffmpeg` `llvm-objcopy` pass, and explicit archiving of target `libc++.a` + `libc++abi.a`.

---

## 6. Workspace, SQLite v7 Library, Notes & POSIX Obsidian Export

- **SQLite v7 Parity (`rocknroll-library`):** Stores `$XDG_DATA_HOME/rocknroll/MeetingLibrary/library.sqlite3` (`chmod 0600`) using bundled static SQLite (`WAL`, `foreign_keys = ON`, `busy_timeout = 5000`, `synchronous = FULL`) with table-for-table parity against `MeetingLibrarySchema` v7 and offline Cyrillic/multilingual Unicode-folded search (`title_folded`, `note_chunks.text_folded`).
- **Markdown Editor & Manual Export:** Per-session live Markdown editor with native `iced` CommonMark/GFM preview (`pulldown-cmark`, zero remote asset execution) and manual `.md` / batch folder / monthly worklog export via `org.freedesktop.portal.FileChooser`.
- **Crash-Safe POSIX Obsidian Vault Export:**
  - Supports Modes A, B, and C using `CoreRust`’s byte-range Markdown scanner and pre-write backups under `$XDG_DATA_HOME/rocknroll/MeetingLibrary/ExportBackups` (latest 20 backups / ≥30 days).
  - Writes temp files inside the target directory, calls `fsync(temp_fd)`, atomically replaces via POSIX `rename()`, and `fsync(parent_dir_fd)` so concurrent reads by Obsidian, Syncthing, or Nextcloud never observe torn files.

---

## 7. Local AI (Zero-CUDA-Hell Base + Optional CUDA Pack) & `--voice-worker`

### 7.1 Local VAD & ASR (`sherpa-onnx` + Static ONNX Runtime)
- Statically links `sherpa-onnx` + **ONNX Runtime** with **WebGPU/Vulkan EP** (`dlopen("libvulkan.so.1")`, accelerating AMD RADV, Intel ANV, and NVIDIA Vulkan drivers out of the box) and runtime-dispatched **CPU (`AVX2`/`AVX-512`/`NEON`)** fallback.
- **Optional Downloadable NVIDIA CUDA 12 EP Pack:** In Settings → Local AI, NVIDIA users can click **Download CUDA Acceleration Pack**, which fetches an **Ed25519-signed** `ort-cuda12` provider bundle into `$XDG_DATA_HOME/rocknroll/runtimes/ort-cuda12/` without bloating the universal `.AppImage` / `.deb` / `.rpm` for non-CUDA systems.
- Uses the exact SHA-256-verified catalog (`silero-vad`, `gigaam-v3-rnnt-punct`, `gigaam-v3-e2e-ctc`, `gigaam-v4-onnx-int8`, `whisper-large-v3-turbo`) stored in `$XDG_DATA_HOME/rocknroll/Models/`, honoring `pause_on_battery` via D-Bus `org.freedesktop.UPower`.

### 7.2 On-Device Attention Judge (`llama.cpp`), Cloud AI & Assistant Skills
- Statically embeds `llama.cpp` (`ggml-vulkan` + CPU) implementing `AttentionJudge`, `ReplyWriter`, `MomentSummarizer`, `MeetingOutcomeWriter`, and `AssistantCommandInterpreter` (`Experiments/AttentionBench` ≥90% Russian/English accuracy, zero missed `"now"` triggers).
- Full parity with Cloud LLM & Realtime clients (`OpenAIRealtimeClient`, `GeminiLiveClient`, `YandexRealtimeClient`, Anthropic, OpenAI-compatible, local Ollama) and `inotify`-watched `Skills/*.md`, `Presets/`, `Knowledge/People.md`, and `TeamContext.md` with native `iced` user-approval modals.

### 7.3 Out-of-Process Voice Cloning (`/proc/self/exe --voice-worker` + `VoxCPM2`)
- `ClonedVoiceBackendRouter` spawns `/proc/self/exe --voice-worker` communicating over a `0600` Unix Domain Socket (`$XDG_RUNTIME_DIR/rocknroll/voice-worker-<pid>.sock`) using length-prefixed binary framing.
- **Kernel Lifecycle & Resource Guards:** On entry, `--voice-worker` calls `prctl(PR_SET_PDEATHSIG, SIGKILL)` (guaranteeing instant kernel cleanup if the GUI dies), applies configurable `RLIMIT_AS` / `/proc/<pid>/statm` RSS monitoring, and enforces hard per-utterance deadlines (`kill(pid, SIGKILL)` on stall) before injecting 48 kHz PCM into WebRTC `SyntheticAudioSource`.

---

## 8. Sync, Calendar, Enterprise Auth, CDP Assistant Board & Local MCP

- **Cross-Device Sync (`rocknroll-sync`):** Client-side **XChaCha20-Poly1305** (`Argon2id` + `HKDF-SHA256`) Synced Folder / WebDAV / S3 drivers + optional **CloudKit Web Services REST** adapter for iPhone/Mac iCloud interop, deferring background pushes during active calls (`DeferredDuringCall`).
- **Calendar & Reminders:** Direct MS Graph, Google Calendar, and CalDAV/ICS connectors firing `org.freedesktop.Notifications` / Portal reminders with one-click Join action and foreground active-call suppression.
- **Enterprise TLS, mTLS & Secrets:**
  - `rustls` loading system CA bundles (`/etc/ssl/certs/ca-certificates.crt`, `/etc/pki/tls/certs/ca-bundle.crt`, `/etc/ssl/ca-bundle.pem`, `SSL_CERT_FILE`) + bundled `AdditionalRootCA` + intermediate-chain handling + `webpki-roots` fallback.
  - mTLS via encrypted PKCS#12 client identities or runtime-`dlopen`ed PKCS#11 modules (`p11-kit-proxy.so` / YubiKey / smartcards).
  - Secrets stored via pure-Rust `oo7` (`org.freedesktop.secrets` D-Bus: GNOME Keyring, KDE KWallet, KeePassXC), falling back cleanly on minimal tiling WMs to a `0600` `XChaCha20-Poly1305` local vault file.
- **WebKit-Free SSO & CDP Assistant Board (`rocknroll_control_board`):**
  - OAuth2 PKCE + loopback (`http://127.0.0.1:<ephemeral>`) / `conferenceguest://` runs in the user’s default browser (`OpenURI` portal / `xdg-open`).
  - For `rocknroll_control_board` (and cookie-gated SSO sheets), an isolated CDP controller launches any installed Chromium-family browser (`google-chrome`, `chromium`, `brave-browser`, `microsoft-edge`) with a dedicated profile (`$XDG_DATA_HOME/rocknroll/BoardProfile`) over `--remote-debugging-pipe` (zero open localhost debug port!). If no Chromium-family browser is installed, Rock’n’Roll prompts to download an **Ed25519-verified** `chromium-headless-shell` runtime pack into `$XDG_DATA_HOME/rocknroll/runtimes/browser/`.
- **Local MCP Server (`28` Native + `7` Offline Tools):**
  - Live app listens on `$XDG_RUNTIME_DIR/rocknroll/mcp.sock` (`chmod 0600` + `SO_PEERCRED` UID verification).
  - Standalone static `rocknroll-mcp` binary bridges stdio ↔ `mcp.sock` when the GUI is running or serves the 7-tool read-only Offline profile directly from `$XDG_DATA_HOME/rocknroll` when closed.

---

## 9. Cryptographic Signing & Universal Distribution (`rock.glowsoft.ru/linux/`)

### 9.1 Cryptographic Release & Runtime Signing
- **Pinned In-Binary Ed25519 Public Key:** `rocknroll` embeds an offline-held Rock’n’Roll Ed25519 public key used to cryptographically verify every **Velopack** update manifest/bundle and every on-demand downloadable runtime pack (`ort-cuda12`, `chromium-headless-shell`) before extraction or execution.
- **GPG Package & Checksum Signing:** Release automation signs `SHA256SUMS` (`SHA256SUMS.asc`), `.deb` packages, and `.rpm` headers with the Rock’n’Roll Release GPG key published at `https://rock.glowsoft.ru/linux/release-key.gpg`.

### 9.2 Three Frictionless Install Paths from One Static Build
All artifacts wrap the **exact same** Bullseye-linked static binaries (`rocknroll` + `rocknroll-mcp`):
1. **Static-Runtime `.AppImage` + `Velopack` (`RockNRoll-linux-{x64,arm64}.AppImage`):**
   - Packaged with a **static FUSE3/FUSE2 universal runtime (`uruntime`) with automatic extract-and-run fallback**—launches out of the box on Ubuntu 22.04/24.04+ **without** `libfuse2` and inside FUSE-restricted VMs/containers.
   - **First-Run Non-Root Self-Integration:** When launched from `~/Downloads` or `/tmp`, offers one-click integration moving the AppImage to `~/.local/share/rocknroll/RockNRoll.AppImage`, writing `~/.local/share/applications/ru.glowsoft.rocknroll.desktop` + hicolor icons, registering `conferenceguest://`, and installing `~/.local/bin/rocknroll-mcp`.
   - **In-App Delta Updates:** Uses the Rust `velopack` crate for background `.nupkg` delta updates (`stable` and `beta` channels).
2. **Universal Zero-Dependency `.deb` & `.rpm` (`rocknroll_<ver>_amd64.deb` / `arm64.deb`, `.x86_64.rpm` / `.aarch64.rpm`):**
   - Generated via `nfpm` declaring **only** `Depends: libc6 (>= 2.31)` / `Requires: glibc >= 2.31`.
   - Double-click installable in GNOME Software / KDE Discover with **no `chmod +x` required**; installs `/opt/rocknroll/rocknroll`, `/usr/bin/rocknroll`, `/usr/bin/rocknroll-mcp`, `/usr/share/applications/ru.glowsoft.rocknroll.desktop`, and `/etc/udev/rules.d/70-rocknroll-hid.rules` (`TAG+="uaccess"`), and supports Velopack updates (`pkexec` policy when updating `/opt/rocknroll`).
3. **One-Line User-Space Installer (`https://rock.glowsoft.ru/linux/install.sh`):**
   - Detects `x86_64` vs. `aarch64`, downloads the `.AppImage` + `.sig` / `SHA256SUMS`, verifies SHA-256, installs into `~/.local/share/rocknroll/`, registers `.desktop` + `conferenceguest://` + `~/.local/bin/rocknroll-mcp`, and launches with zero `sudo`.

### 9.3 Static Hosting Routes (`RockServer/deploy/nginx-rock.conf`)
Mirror `/mac/` and `/win/` with `/linux/`:
- `/linux/stable/latest.json`, `/linux/beta/latest.json`, `/linux/release-key.gpg`, `/linux/install.sh` (`no-store`)
- `/linux/stable/releases.linux-x64.json`, `/linux/stable/releases.linux-arm64.json` (and `/linux/beta/...`, `no-store`)
- `/linux/stable/RockNRoll-linux-{x64,arm64}.AppImage`, `.deb`, `.rpm` channel symlinks (`no-store`)
- `/linux/releases/<immutable versioned .AppImage, .nupkg, .deb, .rpm, SHA256SUMS, .sig>` (`public, max-age=31536000, immutable`)

---

## 10. Acceptance Criteria & Qualification Gates

A v1 Linux release candidate passes qualification only when **all 10 gates** pass on both `linux-x64` and `linux-arm64` across clean distro VMs/containers (Ubuntu 20.04, Ubuntu 24.04 LTS, Debian 12, Fedora Workstation Wayland, and Arch):

1. **Static-Link & `GLIBC_2.31` Audit Gate:** `readelf -d` on `rocknroll` and `rocknroll-mcp` lists *only* `glibc` core libraries (`libc`, `libm`, `libpthread`, `libdl`, `librt`); `objdump -T` confirms zero `GLIBC_*` symbols above `2.31` and zero `GLIBCXX_*` / `CXXABI_*` imports.
2. **WebRTC M157 Provenance & Audio Gate:** `Dependencies/native-linux/sdk.lock.json` hashes & `lk_rtc_*` exports verify clean; `audio_device_unittests` pass; muted join emits strictly zeroed RTP audio until explicit unmute; late permission callbacks never open capture.
3. **4-Engine Live & Synthetic Interop:** Synthetic peer + live `rock.glowsoft.ru/jams/test` verification passes across **Guest, Rock, Telemost, and TrueConf** for muted join, audio/video loopback, screen share + resize, chat, reactions, reconnect rules, and instant Leave.
4. **`wgpu` Rendering, CPU Fallback & Snapshot Gate:** 6 / 12 / 24-participant gallery sustains target FPS on Vulkan and passes headless `LAVAPIPE` / `tiny-skia` CPU fallback without crashing; raw-buffer snapshots match decoded frame dimensions with zero chrome.
5. **Wayland/X11 Screen Share, Echo-Free Audio & PiP Gate:** Portal `ScreenCast` + PipeWire DMA-BUF and X11 fallback stream crisp text (`screen-detail-budget`); system audio share excludes Rock’n’Roll’s own call playback; Floating PiP stays always-on-top on both KDE Wayland and GNOME Wayland (via XWayland fallback); Window Close on tray-less GNOME minimizes instead of creating an invisible call.
6. **Audio Route & HID Mute Gate:** PipeWire/PulseAudio hotplug recovers routes automatically; HFP notice triggers on headset profile drop; `XF86AudioMicMute` and `/dev/hidraw` Usage Page `0x0B` toggle call mute & speakerphone LED.
7. **SQLite v7, Notes & POSIX Obsidian Crash-Safety Gate:** All 36 notes/Obsidian scenarios, Cyrillic folded search, atomic `fsync`+`rename` writes, and conflict backups pass.
8. **Local AI & Isolated `--voice-worker` Gate:** `sherpa-onnx` + `llama.cpp` (`ggml-vulkan` & CPU) pass `Experiments/AttentionBench` and RTF budgets; `/proc/self/exe --voice-worker` passes `VoxCPM2` synthesis, `PR_SET_PDEATHSIG` parent-kill cleanup, RSS cap, and deadline `SIGKILL` recovery.
9. **MCP, CDP Assistant Board & Sync Gate:** All 28 native + 7 offline tools pass `mcp/tests` over `mcp.sock` and `rocknroll-mcp` stdio; CDP `--remote-debugging-pipe` + downloadable headless fallback pass `rocknroll_control_board`; E2EE & CloudKit REST sync complete Linux ↔ Mac ↔ Windows ↔ iPhone roundtrips.
10. **Universal Install & Auto-Update Gate:** Fresh Ubuntu 24.04 (without `libfuse2`), Fedora Wayland, and Debian 11 machines launch `.AppImage` directly, install `.deb`/`.rpm` with zero extra library downloads, handle `conferenceguest://` cold-start deep links, and complete Ed25519-verified Velopack delta updates from `v(N)` to `v(N+1)`.

---

## 11. Snappy UI & Responsiveness Architecture (macOS/iOS/Windows Parity)

`NativeLinuxGuest` inherits `CoreRust`’s responsiveness primitives (`rocknroll-domain::snappy`) and pairs them with Linux-specific non-blocking execution:
1. **Instant Leave & Non-Blocking Rejoin Queue:** `departing_sessions` + synchronous `lk_rtc_set_application_capture_muted(true)` + immediate PiP close + background async WebRTC drain (`pending_join_after_leave`).
2. **Frame-1 Window Paint & Isolated Sidebar:** `iced` paints the initial Home view before D-Bus portal/tray/URI-handler registration, isolating sidebar state from active-speaker audio-level ticks.
3. **Off-UI-Thread Hardware, Portal & D-Bus Polling:** PipeWire/PulseAudio enumeration, `V4L2` device probes, `/dev/hidraw` scans, and `UPower` checks run on background `tokio` / worker threads, never blocking the `iced` render loop.
4. **Bounded Sync Timeouts & Active-Call Deference:** `DeferredDuringCall` pauses background sync I/O whenever a call is live.
5. **Async `wgpu` Video Sink Teardown:** Releasing `wgpu` textures/DMA-BUF imports and detaching WebRTC sinks executes on a dedicated media teardown queue so leaving or paging galleries never stalls UI frames.
6. **Cached Roster Ordering (`RosterOrderCache`) & Viewport Video Subscriptions (`compute_viewport_subscriptions`).**
7. **Single-Query Pre-Truncated History Summaries (`list_history_summaries`) & Bounded Memory Diagnostics (`DiagnosticRingBuffer`).**
8. **Two-Click Instant Meeting & Auto-Copied Wayland/X11 Clipboard Invite Toast (4s auto-dismiss).**
