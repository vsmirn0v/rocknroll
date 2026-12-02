# Isolated Linux WebRTC M157 SDK (`x64` & `arm64`, `glibc 2.31` Baseline)

This directory pins and builds the Linux M157 (`branch-heads/8103`, commit `95554e4a0c5c343fdc989387d9d0ce18e2a2294b`, `DEPS` SHA-256 `d060df2421433efe13a0ab4f227174676f0b07f3c10a4be13b81d8dbe761a86f`, pristine archive SHA-256 `2a719753e99c2c84f5c8365eccbc6cbe77dd19a8da68ab7758faf56c25309074`) WebRTC static archive (`libwebrtc.a`) for `CoreRust` (`livekit` / `webrtc-sys` via `LK_CUSTOM_WEBRTC`) and `NativeLinuxGuest`.

## Build Baseline & ABI Guarantees

- **Sysroot:** Debian 11 Bullseye (`debian_bullseye_{amd64,arm64}-sysroot`, `glibc 2.31`) inside `NativeLinuxGuest/docker/Dockerfile.bullseye`.
- **Hermetic C++ Standard Library:** `use_custom_libcxx = true` (`std::__Cr` inside `libc++.a` + `libc++abi.a`, archived into `libwebrtc.a` alongside shipped headers).
- **Hardware Optionality:** `rtc_link_pipewire = false`, `rtc_dlopen_pulse = true`, X11/VA-API/NVENC lazy-loaded via `Implib.so` trampolines.
- **Symbol Prefixing:** `boringssl_prefix_symbols.txt` and `LK_`-prefixed `ffmpeg` via `llvm-objcopy`.

## Patch Stack

1. `desktop-audio-gate-linux.patch` — Lock-free generation-tagged `AudioDeviceBuffer` / `FineAudioBuffer` capture gate with `__attribute__((visibility("default")))` exports (`lk_rtc_set_application_capture_muted`, `lk_rtc_application_capture_state`, `lk_rtc_unmute_application_capture_if_state`).
2. `screen-detail-budget-linux.patch` — `0.5` bits-per-pixel-per-second screen-share QP threshold with 25% recovery hysteresis for OpenH264 (`modules/video_coding/codecs/h264/h264_encoder_impl.{h,cc}`).
3. `synthetic-audio-source-linux.patch` — `synthetic_external_source` path across `api/audio_options.{h,cc}`, `audio/*`, `call/audio_send_stream.h`, `media/engine/webrtc_voice_engine.cc`, `pc/rtp_sender.{h,cc}`, and `rtc_base/race_checker.h`.
4. `livekit-deps-linux.patch` — `:default` target wiring (`//third_party/zlib`, `rtc_base:log_sinks`, `media:rtc_simulcast_encoder_adapter`, `api/video:adapted_video_track_source`, and `BoringSSLCertificate::ssl()`).
5. `CoreRust/vendor/webrtc-sys/libwebrtc/patches/*` — `add_licenses.patch`, `fix_license_json_parsing.patch`, `fix_desktop_capture_compile.patch`, `fix_pipewire_utils_compile.patch`, `disable_crel.patch`, `david_disable_gun_source_macro.patch`, `disable_sme_for_libyuv.patch`.

## Verify

```sh
python3 Experiments/WebRTCM157/linux/rebuild_linux_sdk.py verify-lock --lock Dependencies/native-linux/sdk.lock.json
python3 -m unittest discover -s Experiments/WebRTCM157/linux -p 'test_*.py' -v
```
