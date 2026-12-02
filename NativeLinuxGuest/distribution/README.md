# Rock'n'Roll Linux Release & Publishing Guide

Universal static Linux builds (`linux-x64` and `linux-arm64`) target **GLIBC <= 2.31** with zero system GTK/WebKit/OpenSSL/`libfuse2` dependencies, packaged as `.AppImage` (static `uruntime`), `.deb`, `.rpm`, and Velopack `.nupkg` delta updates on `https://rock.glowsoft.ru/linux/`.

## 1. One-Command Release (`ship_vm.py`)

Run from the repo root on Apple Silicon macOS (dry-run by default unless `--apply` is passed):

```bash
# Preview every step without starting the VM or touching production:
python3 NativeLinuxGuest/distribution/ship_vm.py --version 0.3.1-beta.3 --channel beta --dry-run

# Full build, test, cross-compile, sign, Ubuntu 24.04 smoke check, and publish:
python3 NativeLinuxGuest/distribution/ship_vm.py --version 0.3.1-beta.3 --channel beta --include-live-tests --apply
```

What `ship_vm.py` automates end to end:
1. Boots `/Volumes/HQ/VMs/ubuntu2404-arm64/start-ubuntu-vm.sh --headless` if SSH (`dev@127.0.0.1:2223`) is down.
2. Syncs source into `/work/repo/` (excluding `.git`, `.build`, `CoreRust/target`, `NativeLinuxGuest/rocknroll-linux-app/target`) so Cargo keeps incremental target caches.
3. Runs `CoreRust` + `rocknroll-linux-app` tests, compiles ARM64 release binaries inside `rocknroll-bullseye:arm64`, and enforces `elf_static_audit.py`.
4. Cross-compiles `x86_64-unknown-linux-gnu` release binaries using `/work/webrtc/src/build/linux/debian_bullseye_amd64-sysroot`, `/work/tools/amd64-gcc-lib`, and the `cc-x64-wrapper.sh` / `cxx-x64-wrapper.sh` / `rust-lld-x64.sh` wrappers, then runs `elf_static_audit.py`.
5. Packages & signs (`release.py`) with offline Ed25519 + GPG keys under `/work/keys/linux-release` and `uruntime` under `/work/tools/uruntime`.
6. Smoke-tests the generated `.AppImage` + `.deb` inside a clean `ubuntu:24.04` container with zero `libfuse2` (plus `Xvfb` GUI + `mcp.sock` probe) and verifies the `x86_64` binaries under `debian:bullseye-slim` (`--platform linux/amd64`).
7. Syncs the signed bundle back to `/Volumes/HQ/VMs/artifacts/rocknroll-linux-{beta,release}/`, runs `publish.py --apply` against `root@kachat.app`, and verifies `rocknroll --check-update <channel>`.

## 2. Host & VM Layout (`/Volumes/HQ`)

- **VM directory:** `/Volumes/HQ/VMs/ubuntu2404-arm64/` (`start-ubuntu-vm.sh`, `stop-ubuntu-vm.sh`, 8 vCPU, 10 GB RAM, SSH `127.0.0.1:2223` user `dev`)
- **SSH key:** `/Volumes/HQ/VMs/keys/rocknroll_vm_ed25519` (use `-o IdentitiesOnly=yes`)
- **Signing key vault:** `/Volumes/HQ/VMs/keys/linux-release/` (`0700` directory / `gnupg/`, `0600` `ed25519_private.pem` & `gpg_private.asc`, mirrored inside VM at `/work/keys/linux-release/`). **Never copy private keys or `.pem`/`.asc` into the git repository.**
- **VM `/work/` disk (`147G`):**
  - `/work/webrtc-sdk/{arm64,x64}` — locked WebRTC M157 SDK (`Dependencies/native-linux/sdk.lock.json`)
  - `/work/webrtc/src/build/linux/debian_bullseye_amd64-sysroot` & `/work/tools/amd64-gcc-lib` — amd64 cross-compile sysroot & CRT libs
  - `/work/tools/uruntime/` — cached `uruntime-appimage-squashfs-{aarch64,x86_64}`
  - `/work/cargo-registry` & `/work/cargo-git` — persistent Cargo cache
- **Tools on VM host:** Docker (`rocknroll-bullseye:arm64`, `ubuntu:24.04`, `debian:bullseye-slim`), `~/.dotnet/tools/vpk` (`1.2.161`), `nfpm`, `gpg`, `openssl`.

> **Important resource rule:** Always stop the Ubuntu VM (`stop-ubuntu-vm.sh`) before booting the Windows 11 VM (`10 GB + 8 GB` RAM + CPU contention).

## 3. Operational Gotchas & Fixes

- **Debug Argon2id test contention (`-- --test-threads=1`):** Unoptimized debug builds of `rocknroll-sync` and `rocknroll-ffi` run Argon2id key derivation during bounded 5s folder-sync tests (`defers_sync_during_active_call_and_completes_when_idle`, `roundtrips_ffi_engine_and_capture_gate`). Always pass `-- --test-threads=1` inside the VM so parallel test threads do not cross the 5s limit.
- **`https://rock.glowsoft.ru/jams/test` CDN `POST` block:** Do not use `/jams/test` as a mandatory release gate when CDN WAF/edge rules block `POST /api/jams/test/join` (`405`). Use a Guest URL such as `https://salutejazz.ru/auxdzr?...` with `--live-smoke` and run the `rocknroll-providers` `--ignored` Jitsi tests (`live_discover_and_connect_jitsi_endpoints`, `live_calendar_resolves_jitsi_links_agnostically`).
- **`binfmt` for `x86_64` Docker smoke on ARM64 Ubuntu:** If `docker run --platform linux/amd64 ...` fails on a fresh VM, reinstall QEMU binfmt once:
  ```bash
  docker run --privileged --rm tonistiigi/binfmt --uninstall qemu-x86_64
  docker run --privileged --rm tonistiigi/binfmt --install amd64
  ```
- **Installing beta channel builds manually on Linux:** `install.sh` defaults `ROCKNROLL_CHANNEL=stable`; pass the env var to `bash` for beta:
  ```bash
  curl -fsSL https://rock.glowsoft.ru/linux/install.sh | ROCKNROLL_CHANNEL=beta bash
  ```

## 4. Production Hosting & Nginx (`root@kachat.app`)

- `NativeLinuxGuest/distribution/publish.py --bundle <dir> --apply` stages over `rsync`, validates digests via `publish_remote.py` under `/var/www/rocknroll/.publish-stage`, atomically swaps files into `/var/www/rocknroll/linux/`, and verifies `Cache-Control: no-store` on `latest.json` and `SHA256SUMS`.
- **Keep release keys & bundle staging completely isolated:** `publish.py` enforces `ALLOWED_REL_RE` so secrets can never be uploaded; `test_release.py` verifies this rejection rule.
- **Website homepage changes (if modifying download buttons):** Rebuild static `rock-web` (`CGO_ENABLED=0 GOOS=linux GOARCH=amd64`), verify `cd RockServer && go test ./...`, and restart `podman restart rock-web` on `root@kachat.app`.

## 5. Verification Before Committing

```bash
python3 -m unittest NativeLinuxGuest/scripts/test_elf_static_audit.py
python3 -m unittest Experiments/WebRTCM157/linux/test_linux_sdk_contract.py
python3 -m unittest NativeLinuxGuest/distribution/test_release.py
```
