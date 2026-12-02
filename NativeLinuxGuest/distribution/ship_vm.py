#!/usr/bin/env python3
"""Host-side orchestrator for building, testing, signing, and publishing Linux releases via the Ubuntu ARM64 VM."""

from __future__ import annotations

import argparse
import pathlib
import shlex
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_VM_DIR = pathlib.Path("/Volumes/HQ/VMs/ubuntu2404-arm64")
DEFAULT_VM_KEY = pathlib.Path("/Volumes/HQ/VMs/keys/rocknroll_vm_ed25519")
DEFAULT_ARTIFACTS_ROOT = pathlib.Path("/Volumes/HQ/VMs/artifacts")
DEFAULT_HOST = "dev@127.0.0.1"
DEFAULT_PORT = 2223
DEFAULT_SALUTEJAZZ_SMOKE_URL = "https://salutejazz.ru/auxdzr?psw=OEoIVQcWFBkHWg9DWAIDCghQEg"

RSYNC_EXCLUDES = (
    ".git",
    ".build",
    "target",
    "CoreRust/target",
    "NativeLinuxGuest/rocknroll-linux-app/target",
    "NativeWindowsGuest/*/bin",
    "NativeWindowsGuest/*/obj",
    "._*",
)


def bundle_dir_for_channel(artifacts_root: pathlib.Path, channel: str) -> pathlib.Path:
    """Return the local /Volumes/HQ artifact output directory for a Linux release channel."""
    suffix = "rocknroll-linux-beta" if channel == "beta" else "rocknroll-linux-release"
    return artifacts_root / suffix


def ssh_options(key_path: pathlib.Path, port: int, *, timeout_seconds: int | None = None) -> list[str]:
    """Return consistent SSH flags for the local Ubuntu VM."""
    opts = [
        "-i", str(key_path),
        "-p", str(port),
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
    ]
    if timeout_seconds is not None:
        opts.extend(["-o", f"ConnectTimeout={timeout_seconds}"])
    return opts


def build_rsync_to_vm_command(repo_root: pathlib.Path, key_path: pathlib.Path, host: str, port: int) -> list[str]:
    """Build the host -> VM rsync command preserving VM Cargo target caches."""
    ssh_transport = "ssh " + " ".join(shlex.quote(arg) for arg in ssh_options(key_path, port))
    cmd = ["rsync", "-az", "--delete"]
    for pattern in RSYNC_EXCLUDES:
        cmd.extend(["--exclude", pattern])
    cmd.extend(["-e", ssh_transport, f"{repo_root}/", f"{host}:/work/repo/"])
    return cmd


def _bullseye_container_cmd(
    *,
    mounts: dict[str, str],
    env_vars: dict[str, str],
    inner_script: str,
) -> str:
    """Format a `docker run --rm rocknroll-bullseye:arm64` command with explicit mounts and env."""
    parts = ["docker run --rm"]
    for src, dst in mounts.items():
        parts.append(f"-v {shlex.quote(src)}:{dst}")
    for key, val in env_vars.items():
        parts.append(f"-e {key}={shlex.quote(val)}")
    parts.append(f"rocknroll-bullseye:arm64 bash -lc {shlex.quote(inner_script)}")
    return " ".join(parts)


def build_arm64_script(*, skip_tests: bool, include_live_tests: bool) -> str:
    """Build the remote shell command for ARM64 tests, release compile, and ELF static audit."""
    lines = ["set -euo pipefail"]
    if not skip_tests:
        lines.extend([
            "cd /workspace/CoreRust",
            # `--test-threads=1` keeps unoptimized debug Argon2id sync tests well under their 5s budget under VM load.
            "cargo test --workspace --target aarch64-unknown-linux-gnu -- --test-threads=1",
            "cargo test -p rocknroll-providers -p rocknroll-ai --features rocknroll-providers/livekit-webrtc,rocknroll-providers/livekit-rustls --target aarch64-unknown-linux-gnu -- --test-threads=1",
        ])
        if include_live_tests:
            lines.append(
                "cargo test -p rocknroll-providers --features rocknroll-providers/livekit-webrtc,rocknroll-providers/livekit-rustls --target aarch64-unknown-linux-gnu -- --ignored live_discover_and_connect_jitsi_endpoints live_calendar_resolves_jitsi_links_agnostically"
            )
    lines.extend([
        "cd /workspace/CoreRust",
        "cargo build --release -p rocknroll-mcp-bin --target aarch64-unknown-linux-gnu",
        "cd /workspace/NativeLinuxGuest/rocknroll-linux-app",
    ])
    if not skip_tests:
        lines.append("cargo test --features livekit-webrtc --target aarch64-unknown-linux-gnu -- --test-threads=1")
    lines.extend([
        "cargo build --release --features livekit-webrtc --target aarch64-unknown-linux-gnu",
        "python3 /workspace/NativeLinuxGuest/scripts/elf_static_audit.py /workspace/CoreRust/target/aarch64-unknown-linux-gnu/release/rocknroll-mcp",
        "python3 /workspace/NativeLinuxGuest/scripts/elf_static_audit.py /workspace/NativeLinuxGuest/rocknroll-linux-app/target/aarch64-unknown-linux-gnu/release/rocknroll",
    ])
    return _bullseye_container_cmd(
        mounts={
            "/work/repo": "/workspace",
            "/work/webrtc-sdk": "/webrtc-sdk:ro",
            "/work/cargo-registry": "/opt/cargo/registry",
            "/work/cargo-git": "/opt/cargo/git",
        },
        env_vars={
            "LK_CUSTOM_WEBRTC": "/webrtc-sdk/arm64",
            "CC": "clang",
            "CXX": "clang++",
            "CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER": "/workspace/NativeLinuxGuest/scripts/rust-lld-arm64.sh",
        },
        inner_script="\n".join(lines),
    )


def build_x64_script() -> str:
    """Build the remote shell command for x86_64 Bullseye cross-compilation and ELF static audit."""
    sysroot = "/work/webrtc/src/build/linux/debian_bullseye_amd64-sysroot"
    inner = "\n".join([
        "set -euo pipefail",
        "cd /workspace/CoreRust",
        "cargo build --release -p rocknroll-mcp-bin --target x86_64-unknown-linux-gnu",
        "cd /workspace/NativeLinuxGuest/rocknroll-linux-app",
        "cargo build --release --features livekit-webrtc --target x86_64-unknown-linux-gnu",
        "python3 /workspace/NativeLinuxGuest/scripts/elf_static_audit.py /workspace/CoreRust/target/x86_64-unknown-linux-gnu/release/rocknroll-mcp",
        "python3 /workspace/NativeLinuxGuest/scripts/elf_static_audit.py /workspace/NativeLinuxGuest/rocknroll-linux-app/target/x86_64-unknown-linux-gnu/release/rocknroll",
    ])
    return _bullseye_container_cmd(
        mounts={
            "/work/repo": "/workspace",
            "/work/webrtc-sdk": "/webrtc-sdk:ro",
            sysroot: f"{sysroot}:ro",
            "/work/tools/amd64-gcc-lib": "/opt/amd64-gcc-lib:ro",
            "/work/cargo-registry": "/opt/cargo/registry",
            "/work/cargo-git": "/opt/cargo/git",
        },
        env_vars={
            "LK_CUSTOM_WEBRTC": "/webrtc-sdk/x64",
            "PKG_CONFIG_ALLOW_CROSS": "1",
            "PKG_CONFIG_SYSROOT_DIR": sysroot,
            "PKG_CONFIG_LIBDIR": f"{sysroot}/usr/lib/x86_64-linux-gnu/pkgconfig:{sysroot}/usr/lib/pkgconfig:{sysroot}/usr/share/pkgconfig",
            "CC": "clang",
            "CXX": "clang++",
            "CC_x86_64_unknown_linux_gnu": "/workspace/NativeLinuxGuest/scripts/cc-x64-wrapper.sh",
            "CXX_x86_64_unknown_linux_gnu": "/workspace/NativeLinuxGuest/scripts/cxx-x64-wrapper.sh",
            "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER": "/workspace/NativeLinuxGuest/scripts/rust-lld-x64.sh",
        },
        inner_script=inner,
    )


_MCP_PROBE_PY = (
    "import json, socket; "
    "s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); "
    "s.connect('/tmp/rt/rocknroll/mcp.sock'); "
    "reqs = ["
    "{'jsonrpc':'2.0','id':1,'method':'initialize','params':{'protocolVersion':'2025-03-26','capabilities':{},'clientInfo':{'name':'smoke','version':'1'}}},"
    "{'jsonrpc':'2.0','id':2,'method':'tools/list','params':{}}"
    "]; "
    "s.sendall(('\\n'.join(json.dumps(r) for r in reqs) + '\\n').encode()); "
    "f = s.makefile(); f.readline(); "
    "tools = json.loads(f.readline())['result']['tools']; "
    "print('MCP tools:', len(tools)); assert len(tools) >= 20"
)

_CONTAINER_SMOKE_ARM64_TMPL = """\
set -euo pipefail
dpkg -l "libfuse2*" 2>/dev/null | grep -q "^ii" && {{ echo "FAIL libfuse2 installed"; exit 1; }} || true
apt-get update -qq && apt-get install -y -qq --no-install-recommends xvfb ca-certificates xauth libxcursor1 libxrandr2 libxi6 libxkbcommon0 libxkbcommon-x11-0 libx11-xcb1 python3 >/dev/null
cp /rel/{arm_ai} /tmp/app.AppImage && chmod +x /tmp/app.AppImage
/tmp/app.AppImage --appimage-extract-and-run --version
ROCKNROLL_FORCE_SOFTWARE_RENDER=1 /tmp/app.AppImage --appimage-extract-and-run --self-check --data-dir /tmp/sc-ai
dpkg -i /rel/{arm_deb} >/dev/null
ROCKNROLL_FORCE_SOFTWARE_RENDER=1 rocknroll --self-check --data-dir /tmp/sc-deb --live-smoke {smoke_q}
export XDG_RUNTIME_DIR=/tmp/rt && mkdir -p "$XDG_RUNTIME_DIR" /tmp/gui-data && chmod 0700 "$XDG_RUNTIME_DIR"
Xvfb :99 -screen 0 1280x800x24 >/tmp/xvfb.log 2>&1 &
XVFB_PID=$!
trap "kill $XVFB_PID 2>/dev/null || true" EXIT
sleep 1
DISPLAY=:99 ROCKNROLL_FORCE_SOFTWARE_RENDER=1 rocknroll --data-dir /tmp/gui-data >/tmp/gui.log 2>&1 &
GUI_PID=$!
for _ in $(seq 1 40); do [ -S "$XDG_RUNTIME_DIR/rocknroll/instance.sock" ] && [ -S "$XDG_RUNTIME_DIR/rocknroll/mcp.sock" ] && break; sleep 0.25; done
DISPLAY=:99 rocknroll "https://jitsi.speechpro.com/DK5" && kill -0 $GUI_PID
{mcp_probe_cmd}
kill $GUI_PID 2>/dev/null || true; wait $GUI_PID 2>/dev/null || true
"""


def build_package_and_smoke_script(
    *,
    version: str,
    channel: str,
    vm_bundle_dir: str,
    skip_smoke: bool,
    smoke_url: str,
) -> str:
    """Build the remote shell command for release.py packaging/signing and clean container smoke tests."""
    v = shlex.quote(version)
    ch = shlex.quote(channel)
    out = shlex.quote(vm_bundle_dir)
    lines = [
        "set -euo pipefail",
        'export PATH="$HOME/.dotnet/tools:$PATH"',
        f"rm -rf {out}",
        " ".join([
            "python3 /work/repo/NativeLinuxGuest/distribution/release.py",
            f"--version {v}",
            f"--channel {ch}",
            "--x64-bin /work/repo/NativeLinuxGuest/rocknroll-linux-app/target/x86_64-unknown-linux-gnu/release/rocknroll",
            "--x64-mcp /work/repo/CoreRust/target/x86_64-unknown-linux-gnu/release/rocknroll-mcp",
            "--arm64-bin /work/repo/NativeLinuxGuest/rocknroll-linux-app/target/aarch64-unknown-linux-gnu/release/rocknroll",
            "--arm64-mcp /work/repo/CoreRust/target/aarch64-unknown-linux-gnu/release/rocknroll-mcp",
            "--cache-dir /work/tools/uruntime",
            "--keys-dir /work/keys/linux-release",
            '--vpk "$HOME/.dotnet/tools/vpk"',
            f"--out {out}",
        ]),
    ]
    if not skip_smoke:
        arm_deb = shlex.quote(f"rocknroll_{version}_arm64.deb")
        arm_ai = shlex.quote(f"RockNRoll-{version}-linux-arm64.AppImage")
        smoke_q = shlex.quote(smoke_url)
        mcp_probe_cmd = "python3 -c " + shlex.quote(_MCP_PROBE_PY)
        arm_smoke = _CONTAINER_SMOKE_ARM64_TMPL.format(
            arm_ai=arm_ai,
            arm_deb=arm_deb,
            smoke_q=smoke_q,
            mcp_probe_cmd=mcp_probe_cmd,
        )
        lines.extend([
            f"docker run --rm --platform linux/arm64 -v {out}/releases:/rel:ro ubuntu:24.04 bash -lc " + shlex.quote(arm_smoke),
            "docker run --rm --platform linux/amd64 "
            "-v /work/repo/NativeLinuxGuest/rocknroll-linux-app/target/x86_64-unknown-linux-gnu/release/rocknroll:/usr/local/bin/rocknroll:ro "
            "-v /work/repo/CoreRust/target/x86_64-unknown-linux-gnu/release/rocknroll-mcp:/usr/local/bin/rocknroll-mcp:ro "
            "debian:bullseye-slim bash -lc "
            + shlex.quote(
                "\n".join([
                    "set -euo pipefail",
                    "/usr/local/bin/rocknroll --version",
                    "ROCKNROLL_FORCE_SOFTWARE_RENDER=1 /usr/local/bin/rocknroll --self-check --data-dir /tmp/sc-x64",
                ])
            ),
        ])
    return "\n".join(lines)


def _run(cmd: list[str], *, dry_run: bool) -> None:
    """Execute a host command or print it cleanly in dry-run mode."""
    print("+", " ".join(shlex.quote(part) for part in cmd), flush=True)
    if not dry_run:
        subprocess.run(cmd, check=True)


def _ssh(host: str, key_path: pathlib.Path, port: int, script: str, *, dry_run: bool) -> None:
    """Execute a shell script on the Ubuntu VM over SSH."""
    cmd = ["ssh", *ssh_options(key_path, port), host, script]
    if dry_run:
        print(f"+ ssh ... {host} <<'EOF'\n{script}\nEOF", flush=True)
        return
    subprocess.run(cmd, check=True)


def _ensure_vm_running(vm_dir: pathlib.Path, key_path: pathlib.Path, host: str, port: int, *, dry_run: bool) -> bool:
    """Ensure the Ubuntu VM is reachable on SSH; return True if this script booted it."""
    if dry_run:
        print(f"+ check SSH on {host}:{port} (would boot {vm_dir / 'start-ubuntu-vm.sh'} if unreachable)", flush=True)
        return False
    probe = subprocess.run(
        ["ssh", *ssh_options(key_path, port, timeout_seconds=3), host, "true"],
        capture_output=True,
        check=False,
    )
    if probe.returncode == 0:
        return False
    start_script = vm_dir / "start-ubuntu-vm.sh"
    if not start_script.is_file():
        raise FileNotFoundError(f"Missing Ubuntu VM start script: {start_script}")
    _run([str(start_script), "--headless"], dry_run=False)
    for _ in range(40):
        res = subprocess.run(
            ["ssh", *ssh_options(key_path, port, timeout_seconds=3), host, "true"],
            capture_output=True,
            check=False,
        )
        if res.returncode == 0:
            return True
        subprocess.run(["sleep", "2"], check=False)
    raise RuntimeError("Timed out waiting for Ubuntu VM SSH readiness")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True, help="Release version (e.g. 0.3.1 or 0.3.1-beta.3)")
    parser.add_argument("--channel", choices=["stable", "beta"], default="beta")
    parser.add_argument("--apply", action="store_true", help="Publish signed bundle to rock.glowsoft.ru/linux/")
    parser.add_argument("--skip-tests", action="store_true", help="Skip Rust test suites (still runs release builds & ELF audit)")
    parser.add_argument("--include-live-tests", action="store_true", help="Run ignored live Jitsi tests in rocknroll-providers")
    parser.add_argument("--skip-smoke", action="store_true", help="Skip clean ubuntu:24.04 & debian:bullseye-slim container smoke checks")
    parser.add_argument("--smoke-url", default=DEFAULT_SALUTEJAZZ_SMOKE_URL, help="Guest invitation URL for --live-smoke")
    parser.add_argument("--keep-vm", action="store_true", help="Leave Ubuntu VM running after completion")
    parser.add_argument("--dry-run", action="store_true", help="Print planned commands without booting VM or publishing")
    parser.add_argument("--vm-dir", type=pathlib.Path, default=DEFAULT_VM_DIR)
    parser.add_argument("--vm-key", type=pathlib.Path, default=DEFAULT_VM_KEY)
    parser.add_argument("--host", default=DEFAULT_HOST)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--artifacts-root", type=pathlib.Path, default=DEFAULT_ARTIFACTS_ROOT)
    args = parser.parse_args(argv)

    booted_vm = _ensure_vm_running(args.vm_dir, args.vm_key, args.host, args.port, dry_run=args.dry_run)
    vm_bundle_dir = "/work/artifacts/" + bundle_dir_for_channel(args.artifacts_root, args.channel).name
    local_bundle = bundle_dir_for_channel(args.artifacts_root, args.channel)

    try:
        _run(build_rsync_to_vm_command(ROOT, args.vm_key, args.host, args.port), dry_run=args.dry_run)
        _ssh(
            args.host,
            args.vm_key,
            args.port,
            build_arm64_script(skip_tests=args.skip_tests, include_live_tests=args.include_live_tests),
            dry_run=args.dry_run,
        )
        _ssh(args.host, args.vm_key, args.port, build_x64_script(), dry_run=args.dry_run)
        _ssh(
            args.host,
            args.vm_key,
            args.port,
            build_package_and_smoke_script(
                version=args.version,
                channel=args.channel,
                vm_bundle_dir=vm_bundle_dir,
                skip_smoke=args.skip_smoke,
                smoke_url=args.smoke_url,
            ),
            dry_run=args.dry_run,
        )
        if not args.dry_run:
            local_bundle.mkdir(parents=True, exist_ok=True)
        ssh_transport = "ssh " + " ".join(shlex.quote(a) for a in ssh_options(args.vm_key, args.port))
        _run(
            ["rsync", "-az", "--delete", "-e", ssh_transport, f"{args.host}:{vm_bundle_dir}/", f"{local_bundle}/"],
            dry_run=args.dry_run,
        )
        publish_cmd = [sys.executable, str(ROOT / "NativeLinuxGuest/distribution/publish.py"), "--bundle", str(local_bundle)]
        _run(publish_cmd, dry_run=args.dry_run)
        if args.apply:
            _run([*publish_cmd, "--apply"], dry_run=args.dry_run)
            _ssh(
                args.host,
                args.vm_key,
                args.port,
                " ".join([
                    "docker run --rm -v /work/repo:/workspace rocknroll-bullseye:arm64",
                    "/workspace/NativeLinuxGuest/rocknroll-linux-app/target/aarch64-unknown-linux-gnu/release/rocknroll",
                    "--check-update",
                    shlex.quote(args.channel),
                ]),
                dry_run=args.dry_run,
            )
    finally:
        if not args.dry_run and not args.keep_vm and booted_vm:
            stop_script = args.vm_dir / "stop-ubuntu-vm.sh"
            if stop_script.is_file():
                _run([str(stop_script)], dry_run=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
