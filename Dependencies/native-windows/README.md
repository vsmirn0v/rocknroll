# Native Windows Build Dependencies

This directory tracks checksum-pinned native dependencies for **Rock’n’Roll for Windows** (`x64` and `arm64`):

1. **`sdk.lock.json`** — Pins the upstream WebRTC M157 (`branch-heads/8103`, `95554e4a0c5c343fdc989387d9d0ce18e2a2294b`) archive and Windows `x64`/`arm64` build recipes under `Experiments/WebRTCM157/win/`.
2. **`onnxruntime.lock.json`** — Pins the shared `onnxruntime.dll` + `DirectML.dll` version shared between `sherpa-onnx` (local VAD/ASR) and `rock-voice-worker.exe` (`VoxCPM2` ONNX synthesis).

See `WINDOWS_NATIVE_SPEC.md` and `WINDOWS_NATIVE_IMPLEMENTATION_PLAN.md` for full build and qualification steps.
