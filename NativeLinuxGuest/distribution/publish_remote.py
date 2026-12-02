"""Standalone standard-library helper executed over SSH on root@kachat.app for /linux/ publication."""

import fcntl
import hashlib
import json
import os
import pathlib
import re
import shutil
import stat
import sys

WEB_ROOT = pathlib.Path("/var/www/rocknroll")
LINUX_ROOT = WEB_ROOT / "linux"
STAGING_ROOT = WEB_ROOT / ".publish-stage"


def digest(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def ensure_dir(path: pathlib.Path, mode: int = 0o755) -> None:
    if path.is_symlink():
        raise ValueError(f"Refusing symlinked directory: {path}")
    if not path.exists():
        path.mkdir(mode=mode, parents=True)
    path.chmod(mode)


def validate_layout(create: bool = False) -> None:
    if create:
        ensure_dir(WEB_ROOT, 0o755)
        ensure_dir(LINUX_ROOT, 0o755)
        ensure_dir(LINUX_ROOT / "releases", 0o755)
        ensure_dir(LINUX_ROOT / "stable", 0o755)
        ensure_dir(LINUX_ROOT / "beta", 0o755)
        ensure_dir(STAGING_ROOT, 0o700)


def apply_stage(plan: dict) -> dict:
    validate_layout(create=True)
    stage_id = plan["stageID"]
    if not re.fullmatch(r"[a-f0-9-]{8,64}", stage_id):
        raise ValueError("Invalid stage ID")
    staging = STAGING_ROOT / stage_id
    if not staging.is_dir():
        raise ValueError(f"Missing staging directory: {staging}")

    lock_fd = os.open(STAGING_ROOT / "publish-linux.lock", os.O_CREAT | os.O_RDWR, 0o600)
    with os.fdopen(lock_fd, "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        files = plan["files"]
        for rel, meta in files.items():
            src = staging / rel
            info = src.lstat()
            if not stat.S_ISREG(info.st_mode):
                raise ValueError(f"Expected regular staged file: {rel}")
            if digest(src) != meta["sha256"] or info.st_size != meta["size"]:
                raise ValueError(f"Staged digest/size mismatch for {rel}")
            src.chmod(meta.get("mode", 0o644))

        for rel, meta in files.items():
            src = staging / rel
            dst = LINUX_ROOT / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            tmp_dst = dst.with_name(f".{dst.name}.{stage_id}.tmp")
            shutil.copy2(src, tmp_dst)
            tmp_dst.chmod(meta.get("mode", 0o644))
            os.replace(tmp_dst, dst)

    shutil.rmtree(staging, ignore_errors=True)
    return {"publishedFiles": len(plan["files"]), "linuxRoot": str(LINUX_ROOT)}


def main() -> int:
    req = json.loads(sys.argv[1])
    op = req["operation"]
    plan = req["plan"]
    if op == "preflight":
        validate_layout(create=False)
        res = {
            "linuxRootExists": LINUX_ROOT.is_dir(),
            "freeBytes": shutil.disk_usage(WEB_ROOT if WEB_ROOT.exists() else WEB_ROOT.parent).free,
        }
        print(json.dumps(res))
        return 0
    if op == "stage":
        validate_layout(create=True)
        stage_id = plan["stageID"]
        if not re.fullmatch(r"[a-f0-9-]{8,64}", stage_id):
            raise ValueError("Invalid stage ID")
        path = STAGING_ROOT / stage_id
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        print(json.dumps({"stage": str(path)}))
        return 0
    if op == "apply":
        res = apply_stage(plan)
        print(json.dumps(res))
        return 0
    raise ValueError(f"Unknown operation: {op}")


if __name__ == "__main__":
    sys.exit(main())
