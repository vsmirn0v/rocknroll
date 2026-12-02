#!/usr/bin/env python3
"""Host-side orchestrator for building, testing, packaging, and smoke-testing Windows releases in the Win11 ARM64 VM."""

from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_VM_DIR = pathlib.Path("/Volumes/HQ/VMs/windows11-arm64")
DEFAULT_VM_KEY = pathlib.Path("/Volumes/HQ/VMs/keys/rocknroll_vm_ed25519")
DEFAULT_ARTIFACTS_ROOT = pathlib.Path("/Volumes/HQ/VMs/artifacts")
DEFAULT_HOST = "dev@127.0.0.1"
DEFAULT_PORT = 2222

ARCHIVE_INCLUDES = (
    "CoreRust",
    "NativeMacGuest/Assets.xcassets/AdditionalRootCA.dataset/AdditionalRootCA.cer",
    "NativeWindowsGuest",
    "Dependencies/native-linux/ai-runtimes.lock.json",
    "Dependencies/native-windows",
)

ARCHIVE_EXCLUDES = (
    "CoreRust/target",
    "NativeWindowsGuest/*/bin",
    "NativeWindowsGuest/*/obj",
    "NativeWindowsGuest/.vs",
    "._*",
)


def ssh_options(key_path: pathlib.Path, port: int, *, timeout_seconds: int | None = None) -> list[str]:
    """Return consistent SSH/SCP base flags for the local Windows 11 VM."""
    opts = [
        "-i", str(key_path),
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
    ]
    if timeout_seconds is not None:
        opts.extend(["-o", f"ConnectTimeout={timeout_seconds}"])
    return opts


def build_tar_command(archive_path: pathlib.Path) -> list[str]:
    """Build a COPYFILE_DISABLE=1 tar archive command stripping AppleDouble and local targets."""
    cmd = ["tar", "-czf", str(archive_path)]
    for pattern in ARCHIVE_EXCLUDES:
        cmd.append(f"--exclude={pattern}")
    cmd.extend(ARCHIVE_INCLUDES)
    return cmd


def build_powershell_extract_command(remote_archive: str = r"C:\Users\dev\win-src.tar.gz") -> str:
    """Format a PowerShell command that extracts the archive into C:\\rocknroll without cmd.exe `if not exist` bugs."""
    ps = (
        "$ErrorActionPreference = 'Stop'; "
        "if (-not (Test-Path C:\\rocknroll)) { New-Item -ItemType Directory C:\\rocknroll | Out-Null }; "
        f"tar.exe -xzf {remote_archive} -C C:\\rocknroll; "
        "if ($LASTEXITCODE -ne 0) { throw 'tar extract failed' }; "
        f"Remove-Item {remote_archive} -Force; "
        "if (-not (Test-Path C:\\rocknroll\\CoreRust\\crates\\rocknroll-domain\\src\\calendar.rs)) { throw 'Missing calendar.rs after extract' }"
    )
    return f'powershell -NoProfile -Command "{ps}"'


def build_vm_build_command(
    *,
    version: str,
    channel: str,
    arch: str,
    skip_tests: bool,
    include_live_tests: bool,
    cert_sha1: str | None,
) -> str:
    """Format the remote PowerShell command invoking NativeWindowsGuest/distribution/vm_build.ps1."""
    parts = [
        "powershell",
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        r"C:\rocknroll\NativeWindowsGuest\distribution\vm_build.ps1",
        "-Version",
        version,
        "-Channel",
        channel,
        "-Arch",
        arch,
    ]
    if skip_tests:
        parts.append("-SkipTests")
    if include_live_tests:
        parts.append("-IncludeLiveTests")
    if cert_sha1:
        parts.extend(["-CertSha1", cert_sha1])
    return " ".join(parts)


def sha256_file(path: pathlib.Path) -> str:
    """Compute lowercase SHA-256 hex digest for a local release artifact."""
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _run(cmd: list[str], *, cwd: pathlib.Path | None = None, env: dict[str, str] | None = None, dry_run: bool) -> None:
    """Run a host subprocess or print it in dry-run mode."""
    print("+", " ".join(shlex.quote(c) for c in cmd), flush=True)
    if not dry_run:
        subprocess.run(cmd, cwd=cwd, env=env, check=True)


def _ssh(host: str, key_path: pathlib.Path, port: int, command: str, *, dry_run: bool, check: bool = True) -> int:
    """Run a command inside the Windows VM over SSH."""
    cmd = ["ssh", *ssh_options(key_path, port), "-p", str(port), host, command]
    print("+", " ".join(shlex.quote(c) for c in cmd), flush=True)
    if dry_run:
        return 0
    res = subprocess.run(cmd, check=check)
    return res.returncode


def _ensure_vm_running(vm_dir: pathlib.Path, key_path: pathlib.Path, host: str, port: int, *, dry_run: bool) -> bool:
    """Ensure the Win11 ARM64 VM is booted headlessly and accepting SSH; return True if started here."""
    if dry_run:
        print(f"+ check SSH on {host}:{port} (would boot {vm_dir / 'start-win11-vm.sh'} --headless if unreachable)", flush=True)
        return False
    probe = subprocess.run(
        ["ssh", *ssh_options(key_path, port, timeout_seconds=3), "-p", str(port), host, "echo OK"],
        capture_output=True,
        check=False,
    )
    if probe.returncode == 0:
        return False
    start_script = vm_dir / "start-win11-vm.sh"
    if not start_script.is_file():
        raise FileNotFoundError(f"Missing Windows VM start script: {start_script}")
    _run([str(start_script), "--headless"], dry_run=False)
    for _ in range(45):
        res = subprocess.run(
            ["ssh", *ssh_options(key_path, port, timeout_seconds=3), "-p", str(port), host, "echo OK"],
            capture_output=True,
            check=False,
        )
        if res.returncode == 0:
            return True
        time.sleep(3)
    raise RuntimeError("Timed out waiting for Windows 11 VM SSH readiness")


def _ensure_interactive_session(
    *,
    vm_dir: pathlib.Path,
    key_path: pathlib.Path,
    host: str,
    port: int,
    password: str | None,
    dry_run: bool,
) -> None:
    """Unlock Windows Session 1 via QEMU HMP if no interactive desktop session is active."""
    if dry_run:
        print(f"+ check `quser` on {host}; if locked, unlock via {vm_dir / 'qmp-helper.py'}", flush=True)
        return
    probe = subprocess.run(
        ["ssh", *ssh_options(key_path, port, timeout_seconds=5), "-p", str(port), host, "quser"],
        capture_output=True,
        text=True,
        check=False,
    )
    if probe.returncode == 0 and "Active" in probe.stdout:
        return
    if not password:
        raise RuntimeError(
            "Windows Session 1 is locked (`quser` inactive). Pass --session-password or set ROCKNROLL_WIN_VM_PASSWORD (see /Volumes/HQ/VMs/README.md) so qmp-helper.py can unlock Session 1."
        )
    qmp = vm_dir / "qmp-helper.py"
    _run([sys.executable, str(qmp), "sendkey", "spc"], dry_run=False)
    time.sleep(2)
    _run([sys.executable, str(qmp), "type-text", password, "--enter"], dry_run=False)
    time.sleep(8)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", default="0.3.0", help="Semantic version for vpk pack and latest.json")
    parser.add_argument("--build", required=True, help="Monotonic build string/number in latest.json (e.g. 4)")
    parser.add_argument("--channel", choices=["stable", "beta"], default="stable")
    parser.add_argument("--arch", choices=["all", "arm64", "x64"], default="all")
    parser.add_argument("--skip-tests", action="store_true")
    parser.add_argument("--include-live-tests", action="store_true")
    parser.add_argument("--skip-smoke", action="store_true")
    parser.add_argument("--session-password", default=os.environ.get("ROCKNROLL_WIN_VM_PASSWORD"))
    parser.add_argument("--cert-sha1", help="Optional Authenticode SHA-1 certificate thumbprint")
    parser.add_argument("--keep-vm", action="store_true", help="Leave Win11 VM running after completion")
    parser.add_argument("--dry-run", action="store_true", help="Print planned commands without booting the VM")
    parser.add_argument("--vm-dir", type=pathlib.Path, default=DEFAULT_VM_DIR)
    parser.add_argument("--vm-key", type=pathlib.Path, default=DEFAULT_VM_KEY)
    parser.add_argument("--host", default=DEFAULT_HOST)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--artifacts-root", type=pathlib.Path, default=DEFAULT_ARTIFACTS_ROOT)
    args = parser.parse_args(argv)

    booted_vm = _ensure_vm_running(args.vm_dir, args.vm_key, args.host, args.port, dry_run=args.dry_run)
    try:
        with tempfile.TemporaryDirectory(prefix="rocknroll-win-sync-") as tmp:
            archive = pathlib.Path(tmp) / "win-src.tar.gz"
            tar_env = os.environ.copy()
            tar_env["COPYFILE_DISABLE"] = "1"
            _run(build_tar_command(archive), cwd=ROOT, env=tar_env, dry_run=args.dry_run)
            _run(
                ["scp", *ssh_options(args.vm_key, args.port), "-P", str(args.port), str(archive), f"{args.host}:C:/Users/dev/win-src.tar.gz"],
                dry_run=args.dry_run,
            )

        _ssh(args.host, args.vm_key, args.port, build_powershell_extract_command(), dry_run=args.dry_run)
        _ssh(
            args.host,
            args.vm_key,
            args.port,
            build_vm_build_command(
                version=args.version,
                channel=args.channel,
                arch=args.arch,
                skip_tests=args.skip_tests,
                include_live_tests=args.include_live_tests,
                cert_sha1=args.cert_sha1,
            ),
            dry_run=args.dry_run,
        )

        if not args.skip_smoke and args.arch in ("all", "arm64"):
            _ensure_interactive_session(
                vm_dir=args.vm_dir,
                key_path=args.vm_key,
                host=args.host,
                port=args.port,
                password=args.session_password,
                dry_run=args.dry_run,
            )
            _ssh(
                args.host,
                args.vm_key,
                args.port,
                rf"powershell -NoProfile -ExecutionPolicy Bypass -File C:\rocknroll\NativeWindowsGuest\distribution\vm_smoke.ps1 -Channel {args.channel} -Runtime win-arm64",
                dry_run=args.dry_run,
            )

        rids = ("win-arm64", "win-x64") if args.arch == "all" else (f"win-{args.arch}",)
        for rid in rids:
            dest = args.artifacts_root / f"rocknroll-{rid}"
            if not args.dry_run:
                if dest.exists():
                    for existing in dest.iterdir():
                        if existing.is_dir() and not existing.is_symlink():
                            shutil.rmtree(existing)
                        else:
                            existing.unlink()
                dest.mkdir(parents=True, exist_ok=True)
            _run(
                ["scp", *ssh_options(args.vm_key, args.port), "-P", str(args.port), f"{args.host}:C:/rocknroll-dist/{rid}/*", str(dest) + "/"],
                dry_run=args.dry_run,
            )

        if args.arch == "all":
            x64_setup = args.artifacts_root / f"rocknroll-win-x64/RockNRoll-{args.channel}-win-x64-Setup.exe"
            arm64_setup = args.artifacts_root / f"rocknroll-win-arm64/RockNRoll-{args.channel}-win-arm64-Setup.exe"
            rel_cmd = [
                sys.executable,
                str(ROOT / "NativeWindowsGuest/distribution/release.py"),
                "--version", args.version,
                "--build", str(args.build),
                "--channel", args.channel,
                "--x64-setup", str(x64_setup),
                "--arm64-setup", str(arm64_setup),
            ]
            print("+", " ".join(shlex.quote(c) for c in rel_cmd), f"> {args.artifacts_root / 'latest.json'}", flush=True)
            if not args.dry_run:
                rendered = subprocess.check_output(rel_cmd, text=True)
                latest_path = args.artifacts_root / "latest.json"
                latest_path.write_text(rendered, encoding="utf-8")
                print(rendered)
                for rid in rids:
                    for item in sorted((args.artifacts_root / f"rocknroll-{rid}").glob("RockNRoll-*")):
                        print(f"{sha256_file(item)}  {item}")
    finally:
        if not args.dry_run and not args.keep_vm and booted_vm:
            _ssh(args.host, args.vm_key, args.port, "shutdown /s /t 0", dry_run=False, check=False)
            stop_script = args.vm_dir / "stop-win11-vm.sh"
            for _ in range(40):
                pid_file = pathlib.Path("/tmp/rocknroll-win11.pid")
                if not pid_file.exists():
                    break
                pid = int(pid_file.read_text(encoding="utf-8").strip())
                try:
                    os.kill(pid, 0)
                except OSError:
                    break
                time.sleep(1)
            if stop_script.is_file():
                _run([str(stop_script)], dry_run=False)
            qcow2 = args.vm_dir / "win11-arm64.qcow2"
            if qcow2.is_file():
                _run(["qemu-img", "check", str(qcow2)], dry_run=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
