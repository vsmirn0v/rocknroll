# Rock’n’Roll for Linux (Maximally Static Universal Package) — Implementation Plan

Date: 1 December 2026  
Source specification: [`LINUX_NATIVE_SPEC.md`](LINUX_NATIVE_SPEC.md)  
Companion core & Windows docs: [`WINDOWS_NATIVE_SPEC.md`](WINDOWS_NATIVE_SPEC.md), [`WINDOWS_NATIVE_IMPLEMENTATION_PLAN.md`](WINDOWS_NATIVE_IMPLEMENTATION_PLAN.md)  
Target platforms: `linux-x64` (`x86_64`) & `linux-arm64` (`aarch64`), `glibc >= 2.31` (Debian 11 Bullseye sysroot baseline) via pure-Rust `iced` + `wgpu` + direct in-process `CoreRust` linkage  
Boundary rule: Existing iOS (`RockNRoll/`), macOS (`NativeMacGuest/`), and Windows (`NativeWindowsGuest/`) targets remain untouched; `CoreRust/` gains only clean `#[cfg(target_os = "linux")]` socket/path/TLS hooks once the active Windows verification completes.

---

## 1. Delivery Strategy & Phased Stage Table

Because `CoreRust/` already implements `rocknroll-domain`, `rocknroll-library` (SQLite v7 + Obsidian byte-scanner/outbox), `rocknroll-providers`, `rocknroll-sync`, and `rocknroll-mcp` (`28` native / `7` offline tools), the Linux effort avoids re-porting core business logic and delivers full v1 parity in **10 stages (Stages 0–9)**, gated from Stage 0 by an automated ELF `DT_NEEDED` (`<= GLIBC_2.31`) static-linking audit.

| Stage | Deliverable | Automated Engineering / UX Gate | Typical Duration (1–2 senior engineers) |
|---|---|---|---|
| **0** | Bullseye (`glibc 2.31`) build containers (`x64` + `arm64`), `elf_static_audit.py` CI gate, unified Clang/`libc++` toolchain, and **custom patched WebRTC M157 Linux SDK** (`Dependencies/native-linux/sdk.lock.json`) | `libwebrtc.a` M157 passes `audio_device_unittests`, exports `lk_rtc_*` & prefixed `boringssl`/`LK_ffmpeg`, and links into `CoreRust` with `DT_NEEDED` = `glibc <= 2.31` only | 5–8 days |
| **1** | `CoreRust` Linux OS wiring (`XDG` paths, `0600` Unix Domain Sockets + `SO_PEERCRED` for MCP & `--voice-worker`, `rustls` system PEM + `AdditionalRootCA`, `oo7` Secret Service + local AEAD vault fallback) | `cargo test --workspace` passes 100% on `linux-x64` & `linux-arm64` including `mcp/tests` over `mcp.sock` and `rocknroll-mcp` stdio | 4–6 days |
| **2** | `rocknroll-linux-platform` crate (PipeWire/Pulse/ALSA hotplug & HFP monitor, kernel `V4L2` + Portal camera feeder, `/dev/hidraw` `0x0B` + `XF86AudioMicMute`, `UPower`, `ksni` tray + `StatusNotifierWatcher` probe) | Synthetic-peer media suite passes muted-start zeroed PCM, unmute/mute, route hotplug, HID mute toggle, and Leave across **Rock, Guest, Telemost, and TrueConf** | 8–11 days |
| **3** | `NativeLinuxGuest` `iced` + `wgpu` Shell & Multi-Call Binary (`rocknroll` + `--voice-worker` stub + standalone `rocknroll-mcp`, 9-locale `cosmic-text` + RTL `ar`, WGSL `NV12`/`I420` BT.709 shader + `tiny-skia` CPU fallback, PiP cascade, tray-less GNOME guard) | Live join to `https://rock.glowsoft.ru/jams/test` + 6/12/24-tile gallery on Vulkan & `LAVAPIPE`/`tiny-skia` CPU; raw-buffer snapshots & GNOME/KDE PiP pass | 10–14 days |
| **4** | Screen/Window Sharing (`org.freedesktop.portal.ScreenCast` + PipeWire DMA-BUF + X11 `Implib.so` fallback), Echo-Free PipeWire System Audio Share, & `wgpu` Presenter Canvas | Share monitor/window + system audio (excluding own call audio) with live resize & `0.5` bpp/s crisp text; Presenter `cutout`/`card`/`beside`/`instrument` + ink stream cleanly | 8–11 days |
| **5** | Workspace UI (`iced` Markdown Notes Editor, native `pulldown-cmark` preview, Portal `FileChooser` manual export, POSIX `fsync`+`rename` Obsidian outbox UI & conflict resolution) | All 36 notes/Obsidian acceptance tests, Cyrillic search, concurrent Syncthing/Obsidian reads, and conflict backups pass on Linux | 5–7 days |
| **6** | Static Local AI (`sherpa-onnx` + static ORT WebGPU/Vulkan EP + CPU, GigaAM v3/v4 & Whisper, `llama.cpp` `ggml-vulkan` + CPU Judge/Writer, downloadable Ed25519 `ort-cuda12` pack) + Isolated `/proc/self/exe --voice-worker` (`VoxCPM2`) | `Experiments/AttentionBench` passes ≥90% accuracy; `--voice-worker` synthesizes 48 kHz PCM, injects via `SyntheticAudioSource`, and survives `PR_SET_PDEATHSIG` / deadline `SIGKILL` | 10–14 days |
| **7** | Calendar Reminders (`org.freedesktop.Notifications`), PKCS#12 + `dlopen` PKCS#11 mTLS, System-Browser PKCE SSO, & Isolated CDP (`--remote-debugging-pipe`) Assistant Board + downloadable `chromium-headless-shell` | Calendar click-to-join, foreground call suppression, mTLS, Jira sync, and `rocknroll_control_board` pass with and without host Chrome installed | 7–10 days |
| **8** | Universal Packaging (`uruntime` static-FUSE `.AppImage` + `Velopack` delta updater + first-run desktop/URI/`rocknroll-mcp` integration, `nfpm` zero-dep `.deb` & `.rpm` + `70-rocknroll-hid.rules`, `install.sh`, Ed25519 + GPG signing, `/linux/` `nginx-rock.conf` routes, Author Support) | Single `.AppImage` launches on fresh Ubuntu 24.04 (no `libfuse2`), `.deb`/`.rpm` install with zero extra packages, `conferenceguest://` deep links & Velopack delta update pass | 6–9 days |
| **9** | Multi-Distro & Dual-Arch Qualification Matrix (`x64` + `arm64`) | All 10 acceptance gates in `LINUX_NATIVE_SPEC.md` §10 signed off with automated artifacts in `.build/native-linux-validation/` | 4–6 days |

*Parallelism:* Stages 4–5 and 6–7 can run in parallel once Stage 2 (`rocknroll-linux-platform`) and Stage 3 (`iced` shell) land. Local Apple Silicon dev/test uses a lightweight Ubuntu/Debian `arm64` VM alongside CI `x64`/`arm64` Bullseye containers.

---

## 2. Binding Engineering Decisions

### 2.1 Hermetic Bullseye Build Container & Unified Clang/`libc++` Toolchain
- **Why Debian 11 Bullseye (`glibc 2.31`):** Matches the exact sysroot expected by `CoreRust/vendor/webrtc-sys/build.rs` (`debian_bullseye_{amd64,arm64}-sysroot`). Linking with `clang++` + `lld` (`-fuse-ld=lld` in `.cargo/config.toml`) inside Bullseye ensures zero `GLIBC_2.32+` (`__libc_start_main@GLIBC_2.34`, `fstat@GLIBC_2.33`, `arc4random@GLIBC_2.36`) symbols leak into any Rust or C++ object file.
- **Unified C++ Standard Library (`std::__Cr`):**
  - `libwebrtc.a` embeds Chromium’s hermetic `libc++.a` and `libc++abi.a` (`use_custom_libcxx=true`, `_LIBCPP_ABI_NAMESPACE=__Cr`), and `webrtc-sys/build.rs` sets `cpp_link_stdlib(None)`.
  - Compile static `libonnxruntime.a` (CPU + Dawn/Vulkan WebGPU EP), `libsherpa-onnx-c-api.a`, and `libllama.a` / `libggml-vulkan.a` using the **same Chromium Clang binary (`third_party/llvm-build/Release+Asserts/bin/clang++`) and hermetic `libc++` headers** (`-nostdinc++ -isystem .../libc++/src/include -D_LIBCPP_ABI_NAMESPACE=__Cr`) so the entire `rocknroll` executable shares **one** static C++ runtime and unwinder with zero `libstdc++.so.6` dependency and zero duplicate `__cxa_*` symbols.
- **CPU Baseline & Runtime SIMD Dispatch:**
  - `x86_64`: Rust/Clang base target `x86-64` (no global `-mavx2`), while `ggml-cpu`, `onnxruntime`, `libvpx`, `libaom`, `libyuv`, and `LK_ffmpeg` compile multi-arch kernels selected at runtime via `CPUID` (`AVX2`, `FMA`, `AVX-512`).
  - `aarch64`: Base target `armv8-a` with `disable_crel.patch` and `disable_sme_for_libyuv.patch` (from `CoreRust/vendor/webrtc-sys/libwebrtc/patches/`), using `getauxval(AT_HWCAP)` runtime dispatch for `DOTPROD`/`FP16`.

### 2.2 Automated ELF Static-Audit Gate (`NativeLinuxGuest/scripts/elf_static_audit.py`)
Run on every CI build of `rocknroll` and `rocknroll-mcp` before packaging:
1. Parse `readelf -d <bin>`: fail if any `NEEDED` shared library is outside `{libc.so.6, libm.so.6, libpthread.so.0, libdl.so.2, librt.so.1, ld-linux-x86-64.so.2, ld-linux-aarch64.so.1}`.
2. Parse `objdump -T <bin>`: fail if any `GLIBC_X.Y` version exceeds `2.31` or if any `GLIBCXX_*` / `CXXABI_*` undefined symbol exists.
3. Verify `RPATH`/`RUNPATH` contains no build-host paths.

### 2.3 Custom WebRTC M157 Linux SDK (`Experiments/WebRTCM157/linux/`)
- **Pinned Source:** Exact `source.tar.gz` (`branch-heads/8103`, commit `95554e4a0c5c343fdc989387d9d0ce18e2a2294b`, SHA-256 `2a719753e99c2c84f5c8365eccbc6cbe77dd19a8da68ab7758faf56c25309074`).
- **GN Arguments (`rebuild_linux_sdk.py`):**
  ```gn
  target_os = "linux"
  target_cpu = "x64" # and separate build with "arm64"
  is_debug = false
  is_clang = true
  use_custom_libcxx = true
  use_custom_libcxx_for_host = true
  use_clang_modules = false
  use_llvm_libatomic = false
  is_component_build = false
  rtc_enable_protobuf = false
  rtc_include_tests = false # true in audio_device_unittests verification pass
  rtc_build_examples = false
  rtc_build_tools = false
  rtc_use_h264 = true
  rtc_use_h265 = true
  rtc_libvpx_build_vp9 = true
  enable_libaom = true
  ffmpeg_branding = "Chrome"
  proprietary_codecs = true
  rtc_use_pipewire = true
  rtc_link_pipewire = false # dlopen libpipewire-0.3.so.0, libgio, libdrm, libgbm
  rtc_use_x11 = true
  rtc_dlopen_pulse = true   # dlopen libpulse.so.0 / libasound.so.2
  enable_stripping = true
  symbol_level = 0
  enable_iterator_debugging = false
  use_rtti = true
  rtc_rust = false
  ```
- **Post-Build Archive Steps:** Mirror `CoreRust/vendor/webrtc-sys/libwebrtc/build_linux.sh` lines 170–252: explicitly build target `libc++.a` + `libc++abi.a`, archive all `obj/**/*.o` (excluding `nasm`), apply `boringssl_prefix_symbols.txt` and `LK_`-prefixed `ffmpeg` `llvm-objcopy` redefinitions, assert `__libcpp_verbose_abort`, `__cxa_throw`, and `lk_rtc_{set_application_capture_muted,application_capture_state,unmute_application_capture_if_state}` are defined, and lock SHA-256 digests in `Dependencies/native-linux/sdk.lock.json`.

### 2.4 Multi-Call `main()` Entry Order (Critical Startup Invariant)
In `NativeLinuxGuest/rocknroll-linux-app/src/main.rs`, the very first lines of `main()` **before** creating a `tokio` runtime, probing D-Bus/Wayland, or touching WebRTC/Vulkan must execute in strict order:
1. **`--voice-worker` Dispatch:** If `std::env::args_os()` starts with `--voice-worker`, immediately call `prctl(PR_SET_PDEATHSIG, SIGKILL)`, apply `RLIMIT_AS`, and enter `rock_voice_worker::run_unix_socket_worker()` — zero GUI or audio device initialization.
2. **`VelopackApp::build().run()`:** Handle Velopack install/update/restart lifecycle hooks immediately and exit if invoked as an updater helper.
3. **Single-Instance & `conferenceguest://` Handoff:** Bind `$XDG_RUNTIME_DIR/rocknroll/instance.sock` (`0600`); if an instance is already running, forward any `conferenceguest://` / HTTPS URL CLI argument over the socket, request window activation (`xdg-activation-v1`), and exit `0`.
4. **Launch `iced` Daemon:** Paint `MainWindow` on frame 1, then spawn background tasks for first-run desktop/URI/`rocknroll-mcp` check, `mcp.sock` listener, tray registration, and hardware monitors.

### 2.5 Universal Packaging Pipeline (`NativeLinuxGuest/distribution/release.py`)
From a single Bullseye build output (`rocknroll` + `rocknroll-mcp` + assets):
1. **Stage `AppDir`:** Place `rocknroll`, `rocknroll-mcp`, `ru.glowsoft.rocknroll.desktop`, `ru.glowsoft.rocknroll.png` (128/256/512), and `NOTICE` / `ThirdPartyNotices.txt`.
2. **Build Velopack Feed & Static-Runtime `.AppImage`:**
   - Run `vpk pack --packId RockNRoll --packVersion <ver> --runtime linux-{x64,arm64} --mainExe rocknroll --icon ... --categories AudioVideo;Network`.
   - Re-stamp / verify the emitted `.AppImage` header uses **pinned `uruntime`** (static FUSE3/FUSE2 mount + automatic extract-and-run fallback when FUSE is absent), eliminating the Ubuntu 22.04/24.04 `libfuse.so.2` failure.
3. **Build Zero-Dependency `.deb` & `.rpm` (`nfpm`):**
   - Package `/opt/rocknroll/{rocknroll,rocknroll-mcp,NOTICE}`, symlinks `/usr/bin/rocknroll` and `/usr/bin/rocknroll-mcp`, `/usr/share/applications/ru.glowsoft.rocknroll.desktop`, icons, `/etc/udev/rules.d/70-rocknroll-hid.rules` (`SUBSYSTEM=="hidraw", ATTRS{bInterfaceClass}=="03", TAG+="uaccess"` scoped to telephony/headset descriptors), and `/usr/share/polkit-1/actions/ru.glowsoft.rocknroll.policy`, with **only** `libc6 (>= 2.31)` / `glibc >= 2.31` declared as package dependencies.
4. **Sign Everything:** Sign Velopack manifests and optional runtime packs (`ort-cuda12`, `chromium-headless-shell`) with the offline Ed25519 key; GPG-sign `SHA256SUMS`, `.deb`, and `.rpm`.

---

## 3. Proposed Monorepo Directory & Crate Layout

```text
conference-guest-ios/
├── CoreRust/
│   ├── Cargo.toml                           # Extended with rocknroll-ai, rocknroll-linux-platform, NativeLinuxGuest bin
│   ├── crates/
│   │   ├── rocknroll-domain/                # Existing shared pure-Rust domain & snappy primitives
│   │   ├── rocknroll-library/               # Existing SQLite v7 & Obsidian scanner/outbox
│   │   ├── rocknroll-media/                 # Existing WebRTC M157 gate, synthetic audio, screen budget
│   │   ├── rocknroll-providers/             # Existing 4-engine runtime + Linux CA/mTLS hooks
│   │   ├── rocknroll-ai/                    # Static sherpa-onnx, llama.cpp (ggml-vulkan), Skills, voice router
│   │   ├── rocknroll-sync/                  # Existing E2EE + CloudKit REST + Calendar/Jira connectors
│   │   ├── rocknroll-mcp/                   # Existing 28/7 MCP engine + Unix socket (SO_PEERCRED) transport
│   │   └── rocknroll-linux-platform/        # Linux V4L2, PipeWire/Pulse/ALSA, Portal ScreenCast, hidraw, oo7, CDP, ksni
│   └── bins/
│       └── rocknroll-mcp/                   # Standalone ~3 MB static stdio <-> mcp.sock / Offline DB bridge
├── NativeLinuxGuest/
│   ├── README.md
│   ├── rocknroll-linux-app/                 # Pure-Rust iced + wgpu desktop shell & --voice-worker multi-call entry
│   │   ├── Cargo.toml
│   │   ├── shaders/yuv_bt709.wgsl           # Zero-copy NV12/I420 -> linear sRGB WGSL shader
│   │   └── src/                             # Home, Meeting, PiP, Presenter, Notes, Assistant, Settings, SelfIntegrate
│   ├── assets/
│   │   ├── ru.glowsoft.rocknroll.desktop
│   │   ├── 70-rocknroll-hid.rules           # Seat uaccess rule for USB headset mute LEDs
│   │   └── fonts/                           # Embedded Inter subset + UI icon glyph fallback
│   ├── docker/
│   │   └── Dockerfile.bullseye              # Reproducible Debian 11 (glibc 2.31) x64 & arm64 build environment
│   ├── scripts/
│   │   ├── elf_static_audit.py              # Enforces DT_NEEDED == glibc <= 2.31 & zero libstdc++
│   │   └── install.sh                       # 1-line non-root user-space AppImage + URI + MCP installer
│   └── distribution/
│       └── release.py                       # Velopack + uruntime AppImage + nfpm .deb/.rpm + Ed25519/GPG signing
├── Experiments/WebRTCM157/
│   ├── linux/
│   │   ├── desktop-audio-gate-linux.patch
│   │   ├── synthetic-audio-source-linux.patch
│   │   ├── screen-detail-budget-linux.patch
│   │   ├── rebuild_linux_sdk.py
│   │   └── test_linux_sdk_contract.py
│   └── ...                                  # Existing macOS/iOS & win/ patches untouched
├── Dependencies/native-linux/
│   ├── README.md
│   ├── sdk.lock.json                        # Pinned linux-x64 & linux-arm64 M157 libwebrtc.a hashes
│   └── ai-runtimes.lock.json                # Pinned static ORT/llama.cpp commits & uruntime/Ed25519 metadata
└── RockServer/deploy/nginx-rock.conf        # Extended with /linux/ static release routes
```

---

## 4. Detailed Stage-by-Stage Work Breakdown

### Stage 0 — Bullseye Toolchain, Static Audit Gate & WebRTC M157 Linux SDK
- Create `NativeLinuxGuest/docker/Dockerfile.bullseye` (`amd64` + `arm64`), `NativeLinuxGuest/scripts/elf_static_audit.py`, and `Experiments/WebRTCM157/linux/{desktop-audio-gate-linux.patch,synthetic-audio-source-linux.patch,screen-detail-budget-linux.patch,rebuild_linux_sdk.py,test_linux_sdk_contract.py}`.
- Build `libwebrtc.a` for `linux-x64` and `linux-arm64`, run `audio_device_unittests`, verify `lk_rtc_*` + `LK_av*` + `__cxa_throw` symbols, and lock digests in `Dependencies/native-linux/sdk.lock.json`.
- **Gate:** `python3 Experiments/WebRTCM157/linux/rebuild_linux_sdk.py verify-lock` and `cargo test -p rocknroll-media --features livekit-webrtc` pass inside Bullseye `x64` & `arm64` with `elf_static_audit.py` green.

### Stage 1 — `CoreRust` Linux OS Hooks (`XDG`, `SO_PEERCRED` Sockets, TLS & Secrets)
- Add Linux XDG directory resolution (`ROCKNROLL_DATA_DIR` / `--data-dir` override) and `0700` `$XDG_RUNTIME_DIR/rocknroll` setup.
- Wire Unix Domain Socket transport (`$XDG_RUNTIME_DIR/rocknroll/mcp.sock`, `0600` + `getsockopt(SO_PEERCRED)` UID check) into `rocknroll-mcp` and `bins/rocknroll-mcp`.
- Verify `rustls` root loading across Debian/Ubuntu/Fedora/openSUSE/NixOS CA bundle paths + `AdditionalRootCA` + intermediate-chain handling, and implement `oo7` Secret Service storage with `XChaCha20-Poly1305` local vault fallback.
- **Gate:** `cargo test --workspace` + `mcp/tests` contract suite pass 100% over both live `mcp.sock` and Offline mode, and `elf_static_audit.py` passes on `rocknroll-mcp`.

### Stage 2 — `rocknroll-linux-platform` (Audio, Camera, HID Mute, Tray & Power)
- Implement `dlopen`-backed PipeWire/PulseAudio/ALSA device enumerator, hotplug route recovery, `GuestAudioProfile` speech/music switching, and `bluez` HFP/A2DP profile advisory.
- Implement pure-Rust `V4L2` `/dev/video*` enumerator + `mmap`/`DMABUF` capture (`NV12`/`YUYV`/`MJPEG` → `I420`/`NV12`) with `org.freedesktop.portal.Camera` fallback.
- Implement `/dev/hidraw*` Usage Page `0x0B` telephony mute/LED sync + `XF86AudioMicMute` / PipeWire source mute listener + optional `pkexec` udev-rule installer helper.
- Implement `UPower` battery listener and `ksni` `StatusNotifierItem` tray + `StatusNotifierWatcher` presence probe.
- **Gate:** Headless synthetic-peer integration tests verify all 4 meeting engines (`Rock`, `Guest`, `Telemost`, `TrueConf`), muted-start zeroed RTP, route hotplug, and HID mute state machine.

### Stage 3 — `NativeLinuxGuest` `iced` + `wgpu` Shell, Video Shaders & PiP Cascade
- Build `rocknroll-linux-app` with `iced` multi-window daemon: Home window (join bar, drag-reorder favorites, 10+ recents, calendar agenda, history, Settings), Meeting window (paginated gallery, camera/share zoom-pan focus, Conversation chat/transcript/catch-up, 4s notices), and `cosmic-text` 9-locale + RTL `ar` support.
- Write `shaders/yuv_bt709.wgsl` custom `iced::widget::shader` pipeline for zero-copy `NV12`/`I420` rendering + `tiny-skia` CPU fallback + off-UI-thread raw-buffer `MeetingSnapshotStore`.
- Implement the 3-step Floating PiP cascade (`xx-pip-v1` / `zwlr_layer_shell_v1` → XWayland `_NET_WM_STATE_ABOVE` on GNOME Wayland → `xdg_toplevel` utility fallback) and the tray-aware Window Close (`X`) vs. Leave guard.
- **Gate:** Live `rock.glowsoft.ru/jams/test` session + 24-participant synthetic gallery pass frame-time, BT.709 color accuracy, CPU fallback (`LIBGL_ALWAYS_SOFTWARE=1`), PiP always-on-top, and `elf_static_audit.py`.

### Stage 4 — Portal Screen Share, Echo-Free System Audio & `wgpu` Presenter
- Integrate `org.freedesktop.portal.ScreenCast` (`zbus`/`ashpd`) → PipeWire DMA-BUF/MemFd into WebRTC `SharedScreenCastStream` + X11 `DesktopCapturer` fallback (excluding Floating PiP).
- Implement PipeWire node-targeted desktop audio capture excluding Rock’n’Roll’s own playback client/PID (with PulseAudio virtual-monitor fallback) so shared audio never echoes remote callers.
- Port Presenter compositor (`cutout`, `card`, `beside`, `instrument`, background image, ink annotations, undo/redo) to an off-screen `wgpu` render target feeding WebRTC outgoing video.
- **Gate:** Live window resize during share, `0.5` bpp/s text legibility check, zero-echo acoustic loopback test when sharing system audio, and Presenter layout/TrueConf track-replacement tests pass.

### Stage 5 — Notes Editor, Manual Export & POSIX Obsidian Vault Integration
- Build per-session `iced` Markdown Notes split-pane editor (preserving cursor/scroll per active call) with sandboxed native `pulldown-cmark` GFM preview.
- Wire `org.freedesktop.portal.FileChooser` for manual `.md` / batch / worklog export and vault folder selection, verifying POSIX `temp` → `fsync` → `rename` → `fsync(dir)` Obsidian Modes A/B/C, conflict UI, and `ExportBackups`.
- **Gate:** All 36 scenarios from `ROCKNROLL_NOTES_OBSIDIAN_IMPLEMENTATION_PLAN.md` pass on Linux ext4/btrfs/tmpfs + simulated concurrent Syncthing/Obsidian readers.

### Stage 6 — Static Local AI (Vulkan + CPU + Optional CUDA) & `--voice-worker`
- Compile static `onnxruntime` (WebGPU/Vulkan EP + CPU), `sherpa-onnx`, and `llama.cpp` (`ggml-vulkan` + CPU) with the Bullseye Clang + hermetic `libc++` toolchain into `rocknroll-ai`.
- Wire Silero VAD, GigaAM v3/v4 (`gigaam-v4-onnx-int8`), Whisper, `AttentionJudge` / `ReplyWriter` / `OutcomeWriter`, Cloud/Realtime voice routers, `inotify` Skills/Presets watcher, and Ed25519-verified optional `ort-cuda12` downloader.
- Complete `/proc/self/exe --voice-worker` (`VoxCPM2` 4-stage pipeline over `voice-worker-<pid>.sock` with `PR_SET_PDEATHSIG`, `RLIMIT_AS`/RSS cap, deadline `SIGKILL`, and `SyntheticAudioSource` 48 kHz injection).
- **Gate:** `Experiments/AttentionBench` meets ≥90% accuracy (`0` missed `"now"` triggers); `--voice-worker` passes cancellation, simulated hang `SIGKILL`, parent-crash cleanup, and `elf_static_audit.py`.

### Stage 7 — Calendar Notifications, mTLS, PKCE SSO & CDP Assistant Board
- Wire MS Graph, Google Calendar, and CalDAV/ICS reminders to `org.freedesktop.Notifications` / Portal notifications (with foreground active-call suppression) and `org.freedesktop.portal.Inhibit`.
- Wire PKCS#12 + runtime-`dlopen` PKCS#11 (`p11-kit-proxy.so`) mTLS, system-browser PKCE loopback / `conferenceguest://` SSO, and Jira sync.
- Implement the isolated CDP (`--remote-debugging-pipe`) controller for `rocknroll_control_board` over installed Chrome/Chromium/Brave/Edge + Ed25519-verified on-demand `chromium-headless-shell` runtime fallback.
- **Gate:** Calendar toast-to-join, PKCS#11/PKCS#12 mTLS test server handshake, and `rocknroll_control_board` MCP tests (both with host Chromium and in clean Firefox-only container via headless pack) pass.

### Stage 8 — Universal Packaging (`.AppImage`, `.deb`, `.rpm`, `install.sh`) & Signing
- Implement first-run non-root self-integration (`~/.local/share/rocknroll/RockNRoll.AppImage`, `.desktop`, icons, `x-scheme-handler/conferenceguest`, `~/.local/bin/rocknroll-mcp`), Rust `velopack` Ed25519-verified updater, and Author Support (`Link this PC`).
- Build `NativeLinuxGuest/distribution/release.py` (`vpk pack` + `uruntime` static-FUSE `.AppImage` + `nfpm` universal `.deb`/`.rpm` + GPG/Ed25519 signatures) and `NativeLinuxGuest/scripts/install.sh`, and add `/linux/` routes to `RockServer/deploy/nginx-rock.conf`.
- **Gate:** `elf_static_audit.py`, `dpkg-deb -I` (`Depends: libc6 (>= 2.31)` only), `rpm -qpR` (`glibc >= 2.31` only), signature verification, and Velopack `v(N) -> v(N+1)` delta update tests pass.

### Stage 9 — Multi-Distro Qualification Matrix
- Automated + interactive qualification across clean VMs/containers (`x64` & `arm64`): Ubuntu 20.04, Ubuntu 24.04 LTS (verifying zero `libfuse2` install needed and zero AppArmor block), Debian 12, Fedora Workstation (GNOME Wayland, no tray), KDE Plasma 6 Wayland, and Arch/Hyprland.
- **Gate:** All 10 qualification gates in `LINUX_NATIVE_SPEC.md` §10 recorded green under `.build/native-linux-validation/`.

---

## 5. Linux-Specific Risk Register & Mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| **C++ stdlib/unwinder collision between `libwebrtc.a` (`std::__Cr` `libc++abi`) and AI libraries (`onnxruntime`, `llama.cpp`)** | Linker duplicate `__cxa_*` errors or runtime exception crashes | Compile `onnxruntime`, `sherpa-onnx`, and `llama.cpp` with the exact same Chromium Clang + hermetic `libc++` headers (`_LIBCPP_ABI_NAMESPACE=__Cr`), verified in Stage 0/6 by `elf_static_audit.py`. |
| **Fresh Ubuntu 22.04 / 24.04+ missing `libfuse.so.2`** | Classic AppImages silently fail to open on double-click | Stamp `.AppImage` with `uruntime` (static musl FUSE3/FUSE2 mount + automatic extract-and-run fallback) AND ship zero-dependency `.deb`/`.rpm` + `install.sh`. |
| **GNOME Wayland blocking `xdg_toplevel` always-on-top & shipping without a system tray** | Floating PiP falls behind windows; closing main window hides active call with no tray icon | Cascade PiP (`xx-pip-v1`/`zwlr_layer_shell_v1` → XWayland `_NET_WM_STATE_ABOVE` on GNOME → `xdg_toplevel`); check D-Bus `StatusNotifierWatcher` on Close and **minimize** (still freeing GPU video sinks) when no tray exists. |
| **Remote echo when sharing desktop audio on PipeWire/PulseAudio** | Remote participants hear their own voices mixed into shared audio | Capture target app `object.serial` or PipeWire sink monitor with Rock’n’Roll’s own playback node explicitly excluded; verify with automated acoustic loopback test in Stage 4. |
| **Accidental `AVX2` / ARM `SME` instruction emission in static archives** | `SIGILL` crash on older `x86-64` CPUs, QEMU VMs, or Apple Silicon Linux VMs | Keep compiler baseline at `x86-64` / `armv8-a`, apply `disable_sme_for_libyuv.patch` + `disable_crel.patch`, and rely strictly on runtime `CPUID`/`AT_HWCAP` dispatch in codecs & AI kernels. |
| **VRAM contention between `wgpu` video, `sherpa-onnx`, `llama.cpp`, and `VoxCPM2` on 4–8 GB iGPUs/dGPUs** | Video frame drops or Vulkan `ERROR_OUT_OF_DEVICE_MEMORY` | Isolate `VoxCPM2` in `/proc/self/exe --voice-worker` with `RLIMIT_AS`/RSS watchdog, serialize background LLM summarization behind live call media, and provide 1-click CPU fallback in Settings. |
| **USB speakerphone `/dev/hidraw*` lacking user write permissions on raw `.AppImage` installs** | Physical headset mute LED doesn’t light up | `XF86AudioMicMute` + PipeWire mute work with zero permissions; `.deb`/`.rpm` preinstall `70-rocknroll-hid.rules` (`TAG+="uaccess"`), and `.AppImage` offers an optional 1-click `pkexec` rule installer. |
| **External MCP clients (`Claude Code`, `Codex`, `Cursor`) breaking across AppImage updates or suffering FUSE mount latency** | Slow or broken MCP stdio tool calls when app updates | Install standalone ~3 MB static `~/.local/bin/rocknroll-mcp` binary refreshed atomically on startup, speaking to `$XDG_RUNTIME_DIR/rocknroll/mcp.sock` (`0600`) or Offline SQLite directly. |
