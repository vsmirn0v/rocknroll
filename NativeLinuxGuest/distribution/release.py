#!/usr/bin/env python3
"""Universal Linux release packager & Ed25519/GPG signer for Rock'n'Roll."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
ORIGIN = "https://rock.glowsoft.ru"
SUPPORTED_RIDS = ("linux-x64", "linux-arm64")
SUPPORTED_CHANNELS = ("stable", "beta")
URUNTIME_VERSION = "v0.8.5"
PINNED_ED25519_PUBKEY_HEX = (
    "c07ed8ff68f71511047f91654c303246b7b19d0e1e01ed9976432a95173de19f"
)


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def run(cmd: list[str | pathlib.Path], cwd: pathlib.Path | None = None, env: dict | None = None) -> None:
    cmd_str = [str(c) for c in cmd]
    res = subprocess.run(cmd_str, cwd=cwd, env=env, text=True, check=False)
    if res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {' '.join(cmd_str)}")


def uruntime_asset_name(rid: str) -> str:
    if rid == "linux-x64":
        return "uruntime-appimage-squashfs-x86_64"
    if rid == "linux-arm64":
        return "uruntime-appimage-squashfs-aarch64"
    raise ValueError(f"Unsupported RID: {rid}")


def ensure_uruntime(rid: str, cache_dir: pathlib.Path) -> pathlib.Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    asset = uruntime_asset_name(rid)
    dest = cache_dir / asset
    if dest.is_file() and dest.stat().st_size > 100_000:
        dest.chmod(0o755)
        return dest
    url = f"https://github.com/VHSgunzo/uruntime/releases/download/{URUNTIME_VERSION}/{asset}"
    urllib.request.urlretrieve(url, dest)
    dest.chmod(0o755)
    return dest


def find_squashfs_offset(raw: bytes) -> int:
    """Finds the true SquashFS 4.0 superblock offset, skipping ELF runtime literals."""
    start = 0
    if len(raw) >= 64 and raw[:4] == b"\x7fELF" and raw[4] == 2:
        e_shoff = struct.unpack_from("<Q", raw, 40)[0]
        e_shentsize, e_shnum = struct.unpack_from("<HH", raw, 58)
        elf_end = e_shoff + e_shentsize * e_shnum
        if 64 <= elf_end < len(raw):
            start = elf_end

    idx = start
    while True:
        pos = raw.find(b"hsqs", idx)
        if pos < 0:
            break
        if pos + 96 <= len(raw):
            inodes, _mkfs_t, bsize, _frags, comp, blog, _flags, _nids, maj, min_ = (
                struct.unpack_from("<IIIIHHHHHH", raw, pos + 4)
            )
            if (
                inodes > 0
                and 1 <= comp <= 6
                and 12 <= blog <= 20
                and bsize == (1 << blog)
                and maj == 4
                and min_ == 0
            ):
                return pos
        idx = pos + 1
    raise RuntimeError("Could not find valid SquashFS 4.0 superblock inside AppImage")


def restamp_appimage_with_uruntime(vpk_appimage: pathlib.Path, uruntime_bin: pathlib.Path) -> None:
    """Replaces the dynamic/AppImageKit ELF stub from vpk pack with static-FUSE uruntime."""
    raw = vpk_appimage.read_bytes()
    offset = find_squashfs_offset(raw)
    rt_bytes = uruntime_bin.read_bytes()
    tmp = vpk_appimage.with_suffix(".AppImage.tmp")
    with tmp.open("wb") as out:
        out.write(rt_bytes)
        out.write(raw[offset:])
    tmp.chmod(0o755)
    tmp.replace(vpk_appimage)


def sign_ed25519_openssl(target: pathlib.Path, priv_pem: pathlib.Path) -> str:
    """Signs `target` bytes with offline Ed25519 private PEM using OpenSSL pkeyutl and returns hex."""
    sig_bin = target.with_name(target.name + ".sig.bin")
    run([
        "openssl",
        "pkeyutl",
        "-sign",
        "-inkey",
        priv_pem,
        "-rawin",
        "-in",
        target,
        "-out",
        sig_bin,
    ])
    sig_hex = sig_bin.read_bytes().hex()
    sig_bin.unlink(missing_ok=True)
    target.with_name(target.name + ".sig").write_text(sig_hex + "\n", encoding="utf-8")
    return sig_hex


def verify_ed25519_openssl(target: pathlib.Path, sig_hex: str, pub_pem: pathlib.Path) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        sig_bin = pathlib.Path(tmp) / "sig.bin"
        sig_bin.write_bytes(bytes.fromhex(sig_hex.strip()))
        run([
            "openssl",
            "pkeyutl",
            "-verify",
            "-pubin",
            "-inkey",
            pub_pem,
            "-rawin",
            "-in",
            target,
            "-sigfile",
            sig_bin,
        ])


def build_nfpm_config(
    *,
    version: str,
    rid: str,
    stage_dir: pathlib.Path,
    rpm_key_file: pathlib.Path | None = None,
) -> str:
    arch = "amd64" if rid == "linux-x64" else "arm64"
    desktop_src = ROOT / "NativeLinuxGuest/assets/ru.glowsoft.rocknroll.desktop"
    udev_src = ROOT / "NativeLinuxGuest/assets/70-rocknroll-hid.rules"
    policy_src = ROOT / "NativeLinuxGuest/assets/ru.glowsoft.rocknroll.policy"
    icon_dir = ROOT / "NativeLinuxGuest/assets/icons/hicolor"
    rpm_sig_block = (
        f"  signature:\n    key_file: \"{rpm_key_file}\"\n"
        if rpm_key_file is not None and rpm_key_file.is_file()
        else ""
    )

    return f"""name: "rocknroll"
arch: "{arch}"
platform: "linux"
version: "{version}"
section: "net"
priority: "optional"
maintainer: "Rock'n'Roll Team <release@rock.glowsoft.ru>"
description: |
  Rock'n'Roll native desktop meeting client (maximally statically linked).
  Supports Guest, Rock (LiveKit), Telemost, and TrueConf with zero non-glibc runtime dependencies.
homepage: "https://rock.glowsoft.ru/"
license: "Proprietary"
overrides:
  deb:
    depends:
      - "libc6 (>= 2.31)"
  rpm:
    depends:
      - "glibc >= 2.31"
rpm:
{rpm_sig_block}  group: "Applications/Communications"
  prefixes:
    - /usr
    - /opt/rocknroll
contents:
  - src: "{stage_dir}/rocknroll"
    dst: "/usr/bin/rocknroll"
    file_info:
      mode: 0755
  - src: "{stage_dir}/rocknroll-mcp"
    dst: "/usr/bin/rocknroll-mcp"
    file_info:
      mode: 0755
  - src: "{desktop_src}"
    dst: "/usr/share/applications/ru.glowsoft.rocknroll.desktop"
    file_info:
      mode: 0644
  - src: "{udev_src}"
    dst: "/etc/udev/rules.d/70-rocknroll-hid.rules"
    file_info:
      mode: 0644
  - src: "{policy_src}"
    dst: "/usr/share/polkit-1/actions/ru.glowsoft.rocknroll.policy"
    file_info:
      mode: 0644
  - src: "{icon_dir}/128x128/apps/ru.glowsoft.rocknroll.png"
    dst: "/usr/share/icons/hicolor/128x128/apps/ru.glowsoft.rocknroll.png"
    file_info:
      mode: 0644
  - src: "{icon_dir}/256x256/apps/ru.glowsoft.rocknroll.png"
    dst: "/usr/share/icons/hicolor/256x256/apps/ru.glowsoft.rocknroll.png"
    file_info:
      mode: 0644
  - src: "{icon_dir}/512x512/apps/ru.glowsoft.rocknroll.png"
    dst: "/usr/share/icons/hicolor/512x512/apps/ru.glowsoft.rocknroll.png"
    file_info:
      mode: 0644
"""


def generate_latest_inventory(
    *,
    version: str,
    build: str,
    channel: str,
    targets: dict[str, dict],
) -> dict:
    if channel not in SUPPORTED_CHANNELS:
        raise ValueError(f"Unsupported channel: {channel}")
    return {
        "schemaVersion": 1,
        "channel": channel,
        "ed25519PublicKeyHex": PINNED_ED25519_PUBKEY_HEX,
        "targets": targets,
    }


def package_rid(
    *,
    rid: str,
    version: str,
    channel: str,
    rocknroll_bin: pathlib.Path,
    mcp_bin: pathlib.Path,
    out_root: pathlib.Path,
    cache_dir: pathlib.Path,
    keys_dir: pathlib.Path,
    vpk_bin: str,
) -> dict:
    if rid not in SUPPORTED_RIDS:
        raise ValueError(f"Unsupported RID: {rid}")
    if not rocknroll_bin.is_file() or not mcp_bin.is_file():
        raise FileNotFoundError(f"Missing binaries for {rid}: {rocknroll_bin}, {mcp_bin}")

    # Enforce strict GLIBC 2.31 ELF gate before packaging!
    run(["python3", ROOT / "NativeLinuxGuest/scripts/elf_static_audit.py", rocknroll_bin, mcp_bin])

    releases_dir = out_root / "releases"
    channel_dir = out_root / channel
    releases_dir.mkdir(parents=True, exist_ok=True)
    channel_dir.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix=f"rock-stage-{rid}-") as tmp:
        stage = pathlib.Path(tmp) / "app"
        stage.mkdir(parents=True)
        shutil.copy2(rocknroll_bin, stage / "rocknroll")
        shutil.copy2(mcp_bin, stage / "rocknroll-mcp")
        (stage / "rocknroll").chmod(0o755)
        (stage / "rocknroll-mcp").chmod(0o755)
        shutil.copy2(
            ROOT / "NativeLinuxGuest/assets/ru.glowsoft.rocknroll.desktop",
            stage / "ru.glowsoft.rocknroll.desktop",
        )
        icon_256 = ROOT / "NativeLinuxGuest/assets/icons/hicolor/256x256/apps/ru.glowsoft.rocknroll.png"
        shutil.copy2(icon_256, stage / "ru.glowsoft.rocknroll.png")

        vpk_out = pathlib.Path(tmp) / "vpk"
        vpk_out.mkdir()
        vpk_channel = f"{channel}-{rid}"
        run([
            vpk_bin,
            "pack",
            "--packId",
            "RockNRoll",
            "--packVersion",
            version,
            "--packDir",
            stage,
            "--mainExe",
            "rocknroll",
            "--packTitle",
            "RockNRoll",
            "--packAuthors",
            "GlowSoft",
            "--channel",
            vpk_channel,
            "--runtime",
            rid,
            "--icon",
            icon_256,
            "--outputDir",
            vpk_out,
        ])

        # Locate vpk outputs and stamp AppImage with static-FUSE uruntime
        vpk_appimages = list(vpk_out.glob("*.AppImage"))
        if len(vpk_appimages) != 1:
            raise RuntimeError(f"Expected 1 AppImage from vpk pack, got {vpk_appimages}")
        raw_appimage = vpk_appimages[0]
        urt = ensure_uruntime(rid, cache_dir)
        restamp_appimage_with_uruntime(raw_appimage, urt)

        ver_appimage = releases_dir / f"RockNRoll-{version}-{rid}.AppImage"
        shutil.copy2(raw_appimage, ver_appimage)
        ver_appimage.chmod(0o755)

        nupkg_files = list(vpk_out.glob("*.nupkg"))
        copied_nupkgs = []
        for np in nupkg_files:
            dst = releases_dir / np.name
            shutil.copy2(np, dst)
            copied_nupkgs.append(dst)
            ch_dst = channel_dir / np.name
            shutil.copy2(np, ch_dst)
            copied_nupkgs.append(ch_dst)

        for candidate in vpk_out.glob("releases*.json"):
            shutil.copy2(candidate, channel_dir / f"releases.{vpk_channel}.json")
            shutil.copy2(candidate, channel_dir / f"releases.{rid}.json")
            break

        for asset_json in vpk_out.glob("assets*.json"):
            shutil.copy2(asset_json, channel_dir / f"assets.{vpk_channel}.json")
            shutil.copy2(asset_json, channel_dir / f"assets.{rid}.json")
            break

        # Build zero-dependency .deb and signed .rpm via nfpm
        rpm_key = keys_dir / "gpg_private.asc"
        nfpm_cfg = pathlib.Path(tmp) / "nfpm.yaml"
        nfpm_cfg.write_text(
            build_nfpm_config(version=version, rid=rid, stage_dir=stage, rpm_key_file=rpm_key),
            encoding="utf-8",
        )

        deb_arch = "amd64" if rid == "linux-x64" else "arm64"
        rpm_arch = "x86_64" if rid == "linux-x64" else "aarch64"
        ver_deb = releases_dir / f"rocknroll_{version}_{deb_arch}.deb"
        ver_rpm = releases_dir / f"rocknroll-{version}-1.{rpm_arch}.rpm"

        run(["nfpm", "package", "--config", nfpm_cfg, "--packager", "deb", "--target", ver_deb])
        run(["nfpm", "package", "--config", nfpm_cfg, "--packager", "rpm", "--target", ver_rpm])

        # Sign .deb (dpkg-sig optional / gpg detached) and .rpm
        priv_ed = keys_dir / "ed25519_private.pem"
        pub_ed = keys_dir / "ed25519_public.pem"
        gnupg_home = keys_dir / "gnupg"
        if priv_ed.is_file():
            app_sig = sign_ed25519_openssl(ver_appimage, priv_ed)
            verify_ed25519_openssl(ver_appimage, app_sig, pub_ed)
            for np in copied_nupkgs:
                sign_ed25519_openssl(np, priv_ed)
        else:
            app_sig = None

        if gnupg_home.is_dir():
            gpg_env = os.environ.copy()
            gpg_env["GNUPGHOME"] = str(gnupg_home)
            for pkg in (ver_deb, ver_rpm, ver_appimage):
                asc = pkg.with_name(pkg.name + ".asc")
                asc.unlink(missing_ok=True)
                run(["gpg", "--batch", "--yes", "--armor", "--detach-sign", "-o", asc, pkg], env=gpg_env)

        # Channel aliases (stable / beta)
        shutil.copy2(ver_appimage, channel_dir / f"RockNRoll-{rid}.AppImage")
        (channel_dir / f"RockNRoll-{rid}.AppImage").chmod(0o755)
        shutil.copy2(ver_deb, channel_dir / f"RockNRoll-{rid}.deb")
        shutil.copy2(ver_rpm, channel_dir / f"RockNRoll-{rid}.rpm")

        return {
            "version": version,
            "build": version.replace(".", ""),
            "downloadURL": f"{ORIGIN}/linux/releases/{ver_appimage.name}",
            "debURL": f"{ORIGIN}/linux/releases/{ver_deb.name}",
            "rpmURL": f"{ORIGIN}/linux/releases/{ver_rpm.name}",
            "sha256": sha256_file(ver_appimage),
            "debSha256": sha256_file(ver_deb),
            "rpmSha256": sha256_file(ver_rpm),
            "ed25519Signature": app_sig,
        }


def finalize_manifests(
    *,
    version: str,
    channel: str,
    targets: dict[str, dict],
    out_root: pathlib.Path,
    keys_dir: pathlib.Path,
) -> None:
    channel_dir = out_root / channel
    releases_dir = out_root / "releases"
    latest = generate_latest_inventory(
        version=version,
        build=version.replace(".", ""),
        channel=channel,
        targets=targets,
    )
    latest_path = channel_dir / "latest.json"
    latest_path.write_text(json.dumps(latest, indent=2) + "\n", encoding="utf-8")

    # Copy install.sh and release-key.gpg to root
    shutil.copy2(ROOT / "NativeLinuxGuest/scripts/install.sh", out_root / "install.sh")
    (out_root / "install.sh").chmod(0o755)
    pub_gpg = keys_dir / "release-key.gpg"
    if pub_gpg.is_file():
        shutil.copy2(pub_gpg, out_root / "release-key.gpg")

    # Build SHA256SUMS across releases + channel aliases
    lines = []
    for folder in (releases_dir, channel_dir):
        if not folder.is_dir():
            continue
        for f in sorted(folder.iterdir()):
            if not f.is_file():
                continue
            if f.name in ("SHA256SUMS", "SHA256SUMS.asc", "SHA256SUMS.sig") or f.name.endswith((".asc", ".sig")):
                continue
            lines.append(f"{sha256_file(f)}  {f.name}")
    sums_text = "\n".join(lines) + "\n"
    sums_path = channel_dir / "SHA256SUMS"
    sums_path.write_text(sums_text, encoding="utf-8")

    priv_ed = keys_dir / "ed25519_private.pem"
    pub_ed = keys_dir / "ed25519_public.pem"
    if priv_ed.is_file():
        sig_latest = sign_ed25519_openssl(latest_path, priv_ed)
        verify_ed25519_openssl(latest_path, sig_latest, pub_ed)
        sig_sums = sign_ed25519_openssl(sums_path, priv_ed)
        verify_ed25519_openssl(sums_path, sig_sums, pub_ed)

    gnupg_home = keys_dir / "gnupg"
    if gnupg_home.is_dir():
        gpg_env = os.environ.copy()
        gpg_env["GNUPGHOME"] = str(gnupg_home)
        asc = channel_dir / "SHA256SUMS.asc"
        asc.unlink(missing_ok=True)
        run(["gpg", "--batch", "--yes", "--armor", "--detach-sign", "-o", asc, sums_path], env=gpg_env)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Package and sign Rock'n'Roll Linux releases")
    parser.add_argument("--version", default="0.3.0")
    parser.add_argument("--channel", choices=list(SUPPORTED_CHANNELS), default="stable")
    parser.add_argument("--x64-bin", type=pathlib.Path)
    parser.add_argument("--x64-mcp", type=pathlib.Path)
    parser.add_argument("--arm64-bin", type=pathlib.Path)
    parser.add_argument("--arm64-mcp", type=pathlib.Path)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    parser.add_argument("--cache-dir", type=pathlib.Path, default=pathlib.Path("/work/tools/uruntime"))
    parser.add_argument("--keys-dir", type=pathlib.Path, default=pathlib.Path("/work/keys/linux-release"))
    parser.add_argument("--vpk", default=str(pathlib.Path.home() / ".dotnet/tools/vpk"))
    args = parser.parse_args(argv)

    targets: dict[str, dict] = {}
    if args.x64_bin and args.x64_mcp:
        targets["linux-x64"] = package_rid(
            rid="linux-x64",
            version=args.version,
            channel=args.channel,
            rocknroll_bin=args.x64_bin,
            mcp_bin=args.x64_mcp,
            out_root=args.out,
            cache_dir=args.cache_dir,
            keys_dir=args.keys_dir,
            vpk_bin=args.vpk,
        )
    if args.arm64_bin and args.arm64_mcp:
        targets["linux-arm64"] = package_rid(
            rid="linux-arm64",
            version=args.version,
            channel=args.channel,
            rocknroll_bin=args.arm64_bin,
            mcp_bin=args.arm64_mcp,
            out_root=args.out,
            cache_dir=args.cache_dir,
            keys_dir=args.keys_dir,
            vpk_bin=args.vpk,
        )
    if not targets:
        raise ValueError("Provide at least one target (--x64-bin/--x64-mcp or --arm64-bin/--arm64-mcp)")

    finalize_manifests(
        version=args.version,
        channel=args.channel,
        targets=targets,
        out_root=args.out,
        keys_dir=args.keys_dir,
    )
    print(json.dumps({"packaged": True, "version": args.version, "targets": list(targets)}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
