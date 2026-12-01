# Isolated Windows WebRTC M157 SDK (`x64` & `arm64`)

This directory pins and builds the Windows M157 (`branch-heads/8103`, commit `95554e4a0c5c343fdc989387d9d0ce18e2a2294b`, `DEPS` SHA-256 `d060df2421433efe13a0ab4f227174676f0b07f3c10a4be13b81d8dbe761a86f`, pristine archive SHA-256 `2a719753e99c2c84f5c8365eccbc6cbe77dd19a8da68ab7758faf56c25309074`) WebRTC build for `CoreRust` (`livekit` / `webrtc-sys` via `LK_CUSTOM_WEBRTC`).

## Windows Build Prerequisites

- Windows 10/11 build host (or Windows 11 ARM64 VM on Apple Silicon)
- Visual Studio 2022 Build Tools (`VC 14.44+`) with Desktop C++ + Windows 11 SDK (`10.0.26100.0`) + ARM64/x64 libs
- LLVM (`llvm-nm.exe` for export verification)
- Chromium `depot_tools` on `PATH` (for `gn`, `ninja`, `clang-cl`)
- Python 3.12+

## Required Patch Stack

Applied inside `webrtc/src`:

1. `desktop-audio-gate-win.patch` — Lock-free `SetApplicationCaptureMuted` / `ApplicationCaptureState` / `UnmuteApplicationCaptureIfState` wired into `modules/audio_device/audio_device_buffer.{h,cc}` and `modules/audio_device/fine_audio_buffer.{h,cc}` plus `extern "C"` `__declspec(dllexport)` exports (`lk_rtc_set_application_capture_muted`, `lk_rtc_application_capture_state`, `lk_rtc_unmute_application_capture_if_state`).
2. `screen-detail-budget-win.patch` — Port of the `0.5` bits-per-pixel-per-second screen-share QP threshold with 25% recovery hysteresis (`threshold = width * height / 2`) for OpenH264 screen sharing (`modules/video_coding/codecs/h264/h264_encoder_impl.{h,cc}`).
3. `synthetic-audio-source-win.patch` — Windows C++ `synthetic_external_source` path across `api/audio_options.{h,cc}`, `audio/*`, `call/audio_send_stream.h`, `media/engine/webrtc_voice_engine.cc`, `pc/rtp_sender.{h,cc}`, and `rtc_base/race_checker.h`.
4. `livekit-deps-win.patch` — `:default` target wiring (`enable_libaom` / `//third_party/zlib`, `rtc_base:log_sinks`, `media:rtc_simulcast_encoder_adapter`, and `BoringSSLCertificate::ssl()`).

Applied inside `webrtc/src/build`:

5. `build-sdk-26100-win.patch` — Pins `SDK_VERSION = '10.0.26100.0'` and `NTDDI_VERSION=NTDDI_WIN11_GE` for Visual Studio 2022 + Windows 11 SDK 26100 toolchains.

## Packaged SDK Layout & Lock Verification

Packaged `LK_CUSTOM_WEBRTC` archives are stored off the system disk at `/Volumes/HQ/VMs/artifacts/webrtc-m157-win/` (`LiveKitWebRTC-m157-win-arm64.tar.gz` and `LiveKitWebRTC-m157-win-x64.tar.gz`) with hashes locked in `Dependencies/native-windows/sdk.lock.json`:

- `lib/webrtc.lib`
- `include/**/*.h` and `include/**/*.inc`
- `args.gn`, `webrtc.ninja`, `desktop_capture.ninja`, `LICENSE.md`, `build-evidence.json`

## Generate & Verify

```sh
python3 Experiments/WebRTCM157/win/rebuild_win_sdk.py gn-args --arch x64 --out .build/webrtc-m157-win/x64
python3 Experiments/WebRTCM157/win/rebuild_win_sdk.py gn-args --arch arm64 --out .build/webrtc-m157-win/arm64
python3 Experiments/WebRTCM157/win/rebuild_win_sdk.py verify-lock --lock Dependencies/native-windows/sdk.lock.json
python3 -m unittest discover -s Experiments/WebRTCM157/win -p 'test_*.py' -v
```

Extract the target archive and point `webrtc-sys` at it via `LK_CUSTOM_WEBRTC`:

```powershell
$env:LK_CUSTOM_WEBRTC = "C:\webrtc-m157-sdk\win-arm64"
```
