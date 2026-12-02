# Rock'n'Roll for Linux (`NativeLinuxGuest`)

Universal, maximally statically linked native Linux client powered by pure-Rust `iced 0.13` (`wgpu` Vulkan/GLES + `tiny-skia` software fallback + `cosmic-text` multilingual/RTL shaping) and `CoreRust/`.

## Architecture
- **`rocknroll` (unified multi-call ELF binary):**
  - Default / URI (`conferenceguest://...`): single-instance `$XDG_RUNTIME_DIR/rocknroll/instance.sock` + `iced::daemon` GUI + Floating PiP window + local `$XDG_RUNTIME_DIR/rocknroll/mcp.sock`.
  - `--voice-worker [socket]`: isolated VoxCPM2 child process (`PR_SET_PDEATHSIG=SIGKILL`, `RLIMIT_AS`, zero GUI/WebRTC overhead).
  - `--self-check [--live-smoke <url>]`: deterministic headless diagnostics + optional live Jam WebRTC smoke test.
  - `--integrate-desktop`: Telegram-style non-root `.desktop`, icon, `conferenceguest://` handler, and `~/.local/bin/rocknroll-mcp` installation.
- **`rocknroll-mcp`:** tiny standalone static stdio <-> `mcp.sock` bridge with offline SQLite v7 fallback.

## Static Linking Gate (`GLIBC <= 2.31`, zero non-glibc `DT_NEEDED`)
All release artifacts are compiled against the Debian 11 Bullseye sysroot (`GLIBC 2.31`) using Clang 21 + Chromium's hermetic `libc++.a` (`std::__Cr`) and `NativeLinuxGuest/scripts/elf_static_audit.py`.

## Building Inside the Bullseye Container
```bash
python3 NativeLinuxGuest/scripts/elf_static_audit.py \
  CoreRust/target/release/rocknroll-mcp \
  NativeLinuxGuest/rocknroll-linux-app/target/release/rocknroll
```

## Distribution (`https://rock.glowsoft.ru/linux/`)
- Static-runtime `.AppImage` (`uruntime` — no `libfuse2` required on Ubuntu 24.04+) + Velopack delta updates
- Universal zero-dependency `.deb` (`Depends: libc6 (>= 2.31)`) & `.rpm` (`Requires: glibc >= 2.31`) with `70-rocknroll-hid.rules`
- One-line user-space installer: `curl -fsSL https://rock.glowsoft.ru/linux/install.sh | bash`
- Full VM build, test, signing, and publish guide: [`NativeLinuxGuest/distribution/README.md`](distribution/README.md) & [`ship_vm.py`](distribution/ship_vm.py)
