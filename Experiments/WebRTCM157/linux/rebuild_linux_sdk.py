#!/usr/bin/env python3
"""Linux M157 WebRTC SDK GN generator, verifier, and evidence packager."""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import sys

PINNED_BRANCH = "branch-heads/8103"
PINNED_COMMIT = "95554e4a0c5c343fdc989387d9d0ce18e2a2294b"
PINNED_DEPS_SHA256 = (
    "d060df2421433efe13a0ab4f227174676f0b07f3c10a4be13b81d8dbe761a86f"
)
PINNED_SOURCE_ARCHIVE_SHA256 = (
    "2a719753e99c2c84f5c8365eccbc6cbe77dd19a8da68ab7758faf56c25309074"
)
REQUIRED_EXPORTS = [
    "lk_rtc_set_application_capture_muted",
    "lk_rtc_application_capture_state",
    "lk_rtc_unmute_application_capture_if_state",
    "__cxa_throw",
    "__libcpp_verbose_abort",
]
PATCH_STACK = [
    "Experiments/WebRTCM157/linux/desktop-audio-gate-linux.patch",
    "Experiments/WebRTCM157/linux/screen-detail-budget-linux.patch",
    "Experiments/WebRTCM157/linux/synthetic-audio-source-linux.patch",
    "Experiments/WebRTCM157/linux/livekit-deps-linux.patch",
    "CoreRust/vendor/webrtc-sys/libwebrtc/patches/add_licenses.patch",
    "CoreRust/vendor/webrtc-sys/libwebrtc/patches/fix_license_json_parsing.patch",
    "CoreRust/vendor/webrtc-sys/libwebrtc/patches/fix_desktop_capture_compile.patch",
    "CoreRust/vendor/webrtc-sys/libwebrtc/patches/fix_pipewire_utils_compile.patch",
    "CoreRust/vendor/webrtc-sys/libwebrtc/patches/disable_crel.patch",
    "CoreRust/vendor/webrtc-sys/libwebrtc/patches/david_disable_gun_source_macro.patch",
    "CoreRust/vendor/webrtc-sys/libwebrtc/patches/disable_sme_for_libyuv.patch",
]


def gn_args_for(arch: str, debug: bool = False, include_tests: bool = False) -> list[str]:
    if arch not in ("x64", "arm64"):
        raise ValueError(f"Unsupported Linux architecture: {arch}")
    return [
        'target_os = "linux"',
        f'target_cpu = "{arch}"',
        f"is_debug = {'true' if debug else 'false'}",
        "is_clang = true",
        "use_custom_libcxx = true",
        "use_custom_libcxx_for_host = true",
        "use_clang_modules = false",
        "use_llvm_libatomic = false",
        "use_rtti = true",
        "rtc_libvpx_build_vp9 = true",
        "enable_libaom = true",
        f"rtc_include_tests = {'true' if include_tests else 'false'}",
        "rtc_build_examples = false",
        "rtc_build_tools = false",
        "is_component_build = false",
        "rtc_enable_protobuf = false",
        "rtc_use_h264 = true",
        "rtc_use_h265 = true",
        'ffmpeg_branding = "Chrome"',
        "proprietary_codecs = true",
        "rtc_use_pipewire = true",
        "rtc_link_pipewire = false",
        "rtc_use_x11 = true",
        "rtc_dlopen_pulse = true",
        "enable_stripping = true",
        "symbol_level = 0",
        "enable_iterator_debugging = false",
        "treat_warnings_as_errors = false",
        "rtc_rust = false",
    ]


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def verify_source_archive(archive: pathlib.Path) -> str:
    if not archive.is_file():
        raise FileNotFoundError(f"Missing M157 source archive: {archive}")
    digest = sha256_file(archive)
    if digest != PINNED_SOURCE_ARCHIVE_SHA256:
        raise RuntimeError(
            f"Archive SHA-256 mismatch: expected {PINNED_SOURCE_ARCHIVE_SHA256}, got {digest}"
        )
    return digest


def build_evidence(arch: str, binary_sha256: str, exports: list[str]) -> dict:
    """Build verified Linux SDK evidence metadata after checking required symbol exports."""
    missing = [sym for sym in REQUIRED_EXPORTS if sym not in exports]
    if missing:
        raise RuntimeError(f"Missing required WebRTC Linux exports: {missing}")
    return {
        "schemaVersion": 1,
        "platform": "linux",
        "arch": arch,
        "glibcBaseline": "2.31",
        "branch": PINNED_BRANCH,
        "commit": PINNED_COMMIT,
        "depsSHA256": PINNED_DEPS_SHA256,
        "sourceArchiveSHA256": PINNED_SOURCE_ARCHIVE_SHA256,
        "binarySHA256": binary_sha256,
        "requiredExports": REQUIRED_EXPORTS,
        "patches": list(PATCH_STACK),
    }


def verify_lockfile(
    lock_path: pathlib.Path,
    repo_root: pathlib.Path | None = None,
) -> dict:
    """Validate sdk.lock.json pinning, patch stack files, exports, and archive SHA-256."""
    if not lock_path.is_file():
        raise FileNotFoundError(f"Missing Linux SDK lockfile: {lock_path}")
    data = json.loads(lock_path.read_text(encoding="utf-8"))
    upstream = data.get("upstream", {})
    if upstream.get("branch") != PINNED_BRANCH:
        raise RuntimeError(f"Branch mismatch: {upstream.get('branch')}")
    if upstream.get("commit") != PINNED_COMMIT:
        raise RuntimeError(f"Commit mismatch: {upstream.get('commit')}")
    if upstream.get("depsSHA256") != PINNED_DEPS_SHA256:
        raise RuntimeError(f"DEPS SHA-256 mismatch: {upstream.get('depsSHA256')}")
    if upstream.get("sourceArchiveSHA256") != PINNED_SOURCE_ARCHIVE_SHA256:
        raise RuntimeError("Source archive SHA-256 mismatch")

    patches = data.get("patches")
    if patches != PATCH_STACK:
        raise RuntimeError(f"Patch stack mismatch: {patches}")
    root = repo_root or pathlib.Path(__file__).resolve().parents[3]
    for rel_patch in patches:
        if not (root / rel_patch).is_file():
            raise FileNotFoundError(f"Missing patch file referenced by lockfile: {rel_patch}")

    targets = data.get("targets", {})
    for target_name in ("linux-x64", "linux-arm64"):
        entry = targets.get(target_name)
        if not entry or entry.get("status") != "verified":
            raise RuntimeError(f"Target {target_name} is not verified")
        sha = entry.get("sha256") or ""
        lib_sha = entry.get("webrtcLibSha256") or ""
        if len(sha) != 64 or len(lib_sha) != 64:
            raise RuntimeError(f"Invalid SHA-256 metadata for {target_name}")
        exports = entry.get("verifiedExports", [])
        missing = [sym for sym in REQUIRED_EXPORTS if sym not in exports]
        if missing:
            raise RuntimeError(f"Target {target_name} missing exports: {missing}")
        archive_path = entry.get("archivePath")
        if archive_path and pathlib.Path(archive_path).exists():
            actual = sha256_file(pathlib.Path(archive_path))
            if actual != sha:
                raise RuntimeError(
                    f"Archive SHA-256 mismatch for {target_name}: expected {sha}, got {actual}"
                )

    return {
        "verified": True,
        "branch": PINNED_BRANCH,
        "commit": PINNED_COMMIT,
        "targets": {k: targets[k]["sha256"] for k in ("linux-x64", "linux-arm64")},
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Linux WebRTC M157 SDK builder")
    sub = parser.add_subparsers(dest="cmd", required=True)

    gn_p = sub.add_parser("gn-args", help="Write args.gn for Linux x64 or arm64")
    gn_p.add_argument("--arch", choices=["x64", "arm64"], required=True)
    gn_p.add_argument("--out", type=pathlib.Path, required=True)
    gn_p.add_argument("--debug", action="store_true")
    gn_p.add_argument("--include-tests", action="store_true")

    ver_p = sub.add_parser("verify-archive", help="Verify pinned M157 source.tar.gz SHA-256")
    ver_p.add_argument("--archive", type=pathlib.Path, required=True)

    lock_p = sub.add_parser("verify-lock", help="Verify sdk.lock.json, patches, and artifacts")
    lock_p.add_argument(
        "--lock",
        type=pathlib.Path,
        default=pathlib.Path("Dependencies/native-linux/sdk.lock.json"),
    )

    args = parser.parse_args(argv)
    if args.cmd == "gn-args":
        args.out.mkdir(parents=True, exist_ok=True)
        out_file = args.out / "args.gn"
        out_file.write_text(
            "\n".join(gn_args_for(args.arch, debug=args.debug, include_tests=args.include_tests))
            + "\n",
            encoding="utf-8",
        )
        print(f"Wrote {out_file}")
        return 0
    if args.cmd == "verify-archive":
        digest = verify_source_archive(args.archive)
        print(json.dumps({"verified": True, "sha256": digest}))
        return 0
    if args.cmd == "verify-lock":
        result = verify_lockfile(args.lock)
        print(json.dumps(result, indent=2))
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
