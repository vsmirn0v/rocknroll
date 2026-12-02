# Native Linux WebRTC M157 & AI Runtime Locks

- **`sdk.lock.json`**: Pins the isolated, static Debian 11 Bullseye (`GLIBC 2.31`) WebRTC M157 (`branch-heads/8103`, commit `95554e4a0c5c343fdc989387d9d0ce18e2a2294b`) builds for both `linux-x64` and `linux-arm64` with Chromium's hermetic `libc++` (`std::__Cr`), BoringSSL + `LK_`-prefixed FFmpeg symbols, PipeWire/Pulse `dlopen`, lock-free `ApplicationCaptureGate`, synthetic audio source, and screen-detail QP hysteresis.
- **`ai-runtimes.lock.json`**: Pins ONNX Runtime (`WebGPU/Vulkan` + `CPU` + optional Ed25519-signed `ort-cuda12`), `llama.cpp` (`ggml-vulkan` + `CPU`), `ListenModels.json`, and optional `chromium-headless-shell`.

Verify lockfile integrity at any time with:
```bash
python3 Experiments/WebRTCM157/linux/rebuild_linux_sdk.py verify-lock
python3 -m unittest Experiments/WebRTCM157/linux/test_linux_sdk_contract.py
```
