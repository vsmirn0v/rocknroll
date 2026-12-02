#!/usr/bin/env python3
"""Verify and atomically publish Rock'n'Roll Linux releases to rock.glowsoft.ru/linux/."""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import shlex
import subprocess
import sys
import urllib.request
import uuid

HOST = "root@kachat.app"
SSH_OPTIONS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15"]
ORIGIN = "https://rock.glowsoft.ru"
ALLOWED_REL_RE = re.compile(
    r"^(?:install\.sh|release-key\.gpg|"
    r"(?:stable|beta)/(?:latest\.json(?:\.sig)?|SHA256SUMS(?:\.asc|\.sig)?|releases\.(?:(?:stable|beta)-)?linux-(?:x64|arm64)\.json|assets\.(?:(?:stable|beta)-)?linux-(?:x64|arm64)\.json|[A-Za-z0-9][A-Za-z0-9._-]*\.nupkg(?:\.sig)?|RockNRoll-linux-(?:x64|arm64)\.(?:AppImage|deb|rpm))|"
    r"releases/[A-Za-z0-9][A-Za-z0-9._-]*\.(?:AppImage|deb|rpm|nupkg|sig|asc))$"
)


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def collect_release_plan(bundle_dir: pathlib.Path) -> dict:
    if not bundle_dir.is_dir():
        raise FileNotFoundError(f"Missing release bundle directory: {bundle_dir}")
    files: dict[str, dict] = {}
    for p in sorted(bundle_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(bundle_dir).as_posix()
        if not ALLOWED_REL_RE.fullmatch(rel):
            raise ValueError(f"Refusing unexpected file in publish plan: {rel}")
        files[rel] = {
            "sha256": sha256_file(p),
            "size": p.stat().st_size,
            "mode": 0o755 if rel.endswith((".sh", ".AppImage")) else 0o644,
        }
    if "install.sh" not in files:
        raise ValueError("Release bundle missing install.sh")
    if "stable/latest.json" not in files and "beta/latest.json" not in files:
        raise ValueError("Release bundle missing stable/latest.json or beta/latest.json")
    return {"files": files}


def remote_call(operation: str, plan: dict) -> dict:
    helper = pathlib.Path(__file__).with_name("publish_remote.py").read_text(encoding="utf-8")
    req = json.dumps({"operation": operation, "plan": plan}, separators=(",", ":"))
    cmd = "python3 - " + shlex.quote(req)
    res = subprocess.run(
        ["ssh", *SSH_OPTIONS, HOST, cmd],
        input=helper,
        text=True,
        capture_output=True,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"Remote {operation} failed: {res.stderr.strip()}")
    return json.loads(res.stdout)


def verify_public_urls(plan: dict) -> None:
    checks = [
        ("install.sh", "no-store"),
        ("release-key.gpg", "no-store"),
    ]
    for ch in ("stable", "beta"):
        if f"{ch}/latest.json" in plan["files"]:
            checks.append((f"{ch}/latest.json", "no-store"))
            checks.append((f"{ch}/SHA256SUMS", "no-store"))
    for rel, expected_cache in checks:
        if rel not in plan["files"]:
            continue
        url = f"{ORIGIN}/linux/{rel}"
        req = urllib.request.Request(url, headers={"Cache-Control": "no-cache"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            if resp.status != 200:
                raise RuntimeError(f"Unexpected HTTP {resp.status} for {url}")
            cc = resp.headers.get("Cache-Control", "").lower()
            if expected_cache not in cc:
                raise RuntimeError(f"Missing {expected_cache} Cache-Control on {url}: {cc}")
            data = resp.read()
            if hashlib.sha256(data).hexdigest() != plan["files"][rel]["sha256"]:
                raise RuntimeError(f"Live digest mismatch at {url}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Publish Rock'n'Roll Linux bundle")
    parser.add_argument("--bundle", type=pathlib.Path, required=True)
    parser.add_argument("--apply", action="store_true", help="Actually publish to rock.glowsoft.ru/linux/")
    args = parser.parse_args(argv)

    plan = collect_release_plan(args.bundle)
    if not args.apply:
        print(json.dumps({"dryRun": True, "fileCount": len(plan["files"]), "files": list(plan["files"])}, indent=2))
        return 0

    pre = remote_call("preflight", plan)
    stage_id = str(uuid.uuid4())
    plan["stageID"] = stage_id
    remote_call("stage", plan)

    stage_path = f"/var/www/rocknroll/.publish-stage/{stage_id}/"
    subprocess.run(
        ["rsync", "-az", str(args.bundle) + "/", f"{HOST}:{stage_path}"],
        check=True,
    )
    applied = remote_call("apply", plan)
    verify_public_urls(plan)
    print(json.dumps({"published": True, "preflight": pre, "applied": applied}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
