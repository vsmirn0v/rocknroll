#!/usr/bin/env python3
"""Velopack Windows release packaging, Authenticode signing, and feed manifest generator."""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import sys

SUPPORTED_ARCHS = ("win-x64", "win-arm64")
SUPPORTED_CHANNELS = ("stable", "beta")


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def velopack_pack_command(
    version: str,
    rid: str,
    channel: str,
    publish_dir: pathlib.Path,
    output_dir: pathlib.Path,
) -> list[str]:
    if rid not in SUPPORTED_ARCHS:
        raise ValueError(f"Unsupported Windows RID: {rid}")
    if channel not in SUPPORTED_CHANNELS:
        raise ValueError(f"Unsupported update channel: {channel}")
    return [
        "vpk",
        "pack",
        "--packId",
        "RockNRoll",
        "--packVersion",
        version,
        "--packDir",
        str(publish_dir),
        "--mainExe",
        "RockNRoll.exe",
        "--channel",
        f"{channel}-{rid}",
        "--runtime",
        rid,
        "--outputDir",
        str(output_dir),
    ]


def signtool_command(target_path: pathlib.Path, cert_sha1: str | None = None) -> list[str]:
    cmd = [
        "signtool",
        "sign",
        "/fd",
        "SHA256",
        "/tr",
        "http://timestamp.digicert.com",
        "/td",
        "SHA256",
    ]
    if cert_sha1:
        cmd.extend(["/sha1", cert_sha1])
    else:
        cmd.append("/a")
    cmd.append(str(target_path))
    return cmd


def generate_latest_inventory(
    version: str,
    build: str,
    channel: str,
    artifacts: dict[str, tuple[str, str]],
    base_url: str = "https://rock.glowsoft.ru/win/releases",
) -> dict:
    if channel not in SUPPORTED_CHANNELS:
        raise ValueError(f"Unsupported channel: {channel}")
    targets = {}
    for rid, (filename, digest) in sorted(artifacts.items()):
        if rid not in SUPPORTED_ARCHS:
            raise ValueError(f"Unsupported RID in inventory: {rid}")
        targets[rid] = {
            "version": version,
            "build": build,
            "downloadURL": f"{base_url.rstrip('/')}/{filename}",
            "sha256": digest.lower(),
        }
    return {
        "schemaVersion": 1,
        "channel": channel,
        "targets": targets,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Windows release helper")
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--channel", choices=list(SUPPORTED_CHANNELS), default="stable")
    parser.add_argument("--x64-setup", type=pathlib.Path)
    parser.add_argument("--arm64-setup", type=pathlib.Path)
    args = parser.parse_args(argv)

    artifacts: dict[str, tuple[str, str]] = {}
    if args.x64_setup:
        artifacts["win-x64"] = (args.x64_setup.name, sha256_file(args.x64_setup))
    if args.arm64_setup:
        artifacts["win-arm64"] = (args.arm64_setup.name, sha256_file(args.arm64_setup))

    inventory = generate_latest_inventory(args.version, args.build, args.channel, artifacts)
    print(json.dumps(inventory, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
