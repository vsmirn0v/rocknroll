# Rock'n'Roll Windows Release & Packaging Guide

WinUI 3 (.NET 8 self-contained, unpackaged) + C++/WinRT `RockNRoll.MediaBridge` + `CoreRust` (`rocknroll_core.dll` compiled with WebRTC M157) targeting both **`win-arm64`** and **`win-x64`**.

## 1. One-Command Build, Test, Smoke Check & Artifact Export (`ship_vm.py`)

Run from the repo root on Apple Silicon macOS (stops cleanly after exporting installers to `/Volumes/HQ/VMs/artifacts/`):

```bash
# Preview the full Windows pipeline without booting the VM:
python3 NativeWindowsGuest/distribution/ship_vm.py --version 0.3.0 --build 4 --channel stable --dry-run

# Build ARM64 + x64, run Rust + .NET tests + live Jitsi checks + Session 1 GUI smoke, and export installers:
ROCKNROLL_WIN_VM_PASSWORD='<see /Volumes/HQ/VMs/README.md>' \
  python3 NativeWindowsGuest/distribution/ship_vm.py --version 0.3.0 --build 4 --channel stable --include-live-tests
```

What `ship_vm.py` automates end to end:
1. Boots `/Volumes/HQ/VMs/windows11-arm64/start-win11-vm.sh --headless` if SSH (`dev@127.0.0.1:2222`) is not already up.
2. Archives `CoreRust`, `NativeWindowsGuest`, `AdditionalRootCA.cer`, `Dependencies/native-linux/ai-runtimes.lock.json`, and `Dependencies/native-windows` using `COPYFILE_DISABLE=1 tar` (`--exclude='._*'`), preserving `C:\rocknroll\CoreRust\target` caches.
3. Extracts via PowerShell `tar.exe` into `C:\rocknroll` and purges any `._*` AppleDouble files.
4. Runs `vm_build.ps1` inside the VM:
   - **`win-arm64` (`vcvarsarm64.bat` + `C:\webrtc-sdk\win-arm64`):** `CoreRust` unit tests (`-- --test-threads=1`), `livekit-webrtc` / `livekit-native-tls` tests, `--release` `rocknroll-ffi` / `rocknroll-mcp-bin` / `rock-voice-worker`, `MSBuild RockNRoll.MediaBridge Release|ARM64`, `dotnet test RockNRoll.Core.Tests`, self-contained `dotnet publish`, and `vpk pack`.
   - **`win-x64` (`vcvarsarm64_amd64.bat` + `C:\webrtc-sdk\win-x64`):** `--target x86_64-pc-windows-msvc` release Rust binaries, `MSBuild RockNRoll.MediaBridge Release|x64`, self-contained `dotnet publish -p:CoreRustOutDir=...`, and `vpk pack`.
5. Unlocks Windows console `Session 1` if needed via `qmp-helper.py` (`sendkey spc` + password), then runs `vm_smoke.ps1` (`Setup.exe --silent` -> `schtasks /IT` launch -> verifies `Responding: True`, zero crash events, and `startup.log`).
6. Copies `win-arm64` & `win-x64` packages back to `/Volumes/HQ/VMs/artifacts/rocknroll-win-{arm64,x64}/`, generates `/Volumes/HQ/VMs/artifacts/latest.json` via `release.py`, shuts down Windows gracefully (`shutdown /s /t 0`), and checks `win11-arm64.qcow2` with `qemu-img check`.

## 2. Host & VM Layout (`/Volumes/HQ`)

- **VM directory:** `/Volumes/HQ/VMs/windows11-arm64/` (`start-win11-vm.sh --headless`, `stop-win11-vm.sh`, `qmp-helper.py`, 4 vCPU, 8 GB RAM, SSH `127.0.0.1:2222` user `dev`)
- **Credentials & SSH key:** `/Volumes/HQ/VMs/keys/rocknroll_vm_ed25519` (credentials in `/Volumes/HQ/VMs/README.md`; **never commit VM passwords or signing secrets to git**).
- **Preinstalled Windows tools inside VM:** Visual Studio 2022 Build Tools `17.14.x` (`vcvarsarm64.bat`, `vcvarsarm64_amd64.bat`) + Win11 SDK `10.0.26100.0`, `.NET 8.0 SDK` (`arm64`), `vpk 1.2.161`, `Rustup`/`rustc` (`aarch64-pc-windows-msvc` + `x86_64-pc-windows-msvc`), `LLVM`, and `C:\webrtc-sdk\win-{arm64,x64}` (`Dependencies/native-windows/sdk.lock.json`).

> **Important resource rule:** Never run the Ubuntu VM (`10 GB`) and Windows 11 VM (`8 GB`) simultaneously on a single laptop host; shut down Ubuntu first via `stop-ubuntu-vm.sh`.

## 3. Critical Windows VM Gotchas

1. **Always unlock Session 1 before WinUI GUI smoke tests:** Headless Windows 11 boots straight to the lock screen (`quser` reports `No User exists for *`), so `schtasks /IT` refuses to launch the GUI (`Last Result: 267011`). Send `sendkey spc` + password via `qmp-helper.py`, verify `quser` shows `console 1 Active`, and launch via `schtasks /Create ... /IT` because OpenSSH itself runs in non-interactive Session 0.
2. **Never chain `cmd /c "if not exist DIR mkdir DIR && command"`:** In `cmd.exe`, `&&` executes *inside* the `if not exist` branch, so once `C:\rocknroll` already exists, the `tar` extract is silently skipped! Always extract from PowerShell (`ship_vm.py` handles this cleanly).
3. **Strip AppleDouble (`._*`) files before compiling:** macOS resource forks break Clang/MSBuild/WiX unless `COPYFILE_DISABLE=1 tar` (`--exclude='._*'`) and recursive `._*` cleanup run first.
4. **Pass `-- --test-threads=1` to `cargo test`:** Prevents unoptimized debug Argon2id folder-sync tests (`rocknroll-sync`, `rocknroll-ffi`) from hitting their 5s timeout under parallel load.
5. **Rebuild UniFFI C# bindings whenever `CoreRust` FFI signatures change:** Run `NativeWindowsGuest/generate-bindings.sh` (or `uniffi-bindgen-cs`) before packaging.

## 4. Authenticode Code Signing & Web Hosting Status

- Current `/Volumes/HQ/VMs/artifacts/rocknroll-win-{arm64,x64}/` installers are **unsigned** (`vpk` warns `No signing parameters provided`).
- When an OV/EV certificate or Azure Trusted Signing profile is configured on Windows, pass `--cert-sha1 <THUMBPRINT>` to `ship_vm.py` (or use `release.py --cert-sha1`).
- `RockServer/deploy/nginx-rock.conf` does **not** yet expose `/win/` on `https://rock.glowsoft.ru/win/releases/` (nor does `RockServer/site/index.html` link Windows yet) so users are not prompted with unsigned SmartScreen warnings.

## 5. Repo Unit Checks

```bash
python3 -m unittest NativeWindowsGuest/distribution/test_release.py
python3 -m unittest Experiments/WebRTCM157/win/test_win_sdk_contract.py
```
