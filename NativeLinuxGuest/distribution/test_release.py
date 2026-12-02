from __future__ import annotations

import pathlib
import struct
import subprocess
import sys
import tempfile
import unittest

DIST_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(DIST_DIR))

import publish  # noqa: E402
import release  # noqa: E402
import ship_vm  # noqa: E402


class LinuxDistributionTests(unittest.TestCase):
    def test_nfpm_config_restricts_dependencies_to_glibc_231(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake_key = pathlib.Path(tmp) / "gpg_private.asc"
            fake_key.write_text("KEY", encoding="utf-8")
            cfg = release.build_nfpm_config(
                version="0.3.0",
                rid="linux-x64",
                stage_dir=pathlib.Path("/tmp/stage"),
                rpm_key_file=fake_key,
            )
            self.assertIn('libc6 (>= 2.31)', cfg)
            self.assertIn('glibc >= 2.31', cfg)
            self.assertIn(f'key_file: "{fake_key}"', cfg)
            self.assertNotIn("libgtk", cfg)
            self.assertNotIn("libfuse2", cfg)
            self.assertNotIn("libssl", cfg)
            self.assertIn("70-rocknroll-hid.rules", cfg)

    def test_publish_plan_validates_strict_filenames_and_rejects_unexpected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "install.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            (root / "release-key.gpg").write_text("key", encoding="utf-8")
            (root / "stable").mkdir()
            (root / "stable" / "latest.json").write_text("{}", encoding="utf-8")
            (root / "stable" / "SHA256SUMS").write_text("abc  x\n", encoding="utf-8")
            (root / "stable" / "releases.stable-linux-x64.json").write_text("{}", encoding="utf-8")
            (root / "stable" / "RockNRoll-0.3.0-stable-linux-x64-full.nupkg").write_bytes(b"PK")
            (root / "releases").mkdir()
            (root / "releases" / "RockNRoll-0.3.0-linux-x64.AppImage").write_bytes(b"ELF")

            plan = publish.collect_release_plan(root)
            self.assertIn("install.sh", plan["files"])
            self.assertIn("stable/releases.stable-linux-x64.json", plan["files"])
            self.assertIn("stable/RockNRoll-0.3.0-stable-linux-x64-full.nupkg", plan["files"])
            self.assertIn("releases/RockNRoll-0.3.0-linux-x64.AppImage", plan["files"])

            (root / "ed25519_private.pem").write_text("SECRET", encoding="utf-8")
            with self.assertRaises(ValueError):
                publish.collect_release_plan(root)

    def test_find_squashfs_offset_skips_false_hsqs_magic_in_runtime(self) -> None:
        fake_runtime = bytearray(b"ELF_STUB_DATA" + b"hsqst\x19=s" + b"\x00" * 120)
        sqfs_header = bytearray(96)
        sqfs_header[0:4] = b"hsqs"
        struct.pack_into("<IIIIHHHHHH", sqfs_header, 4, 19, 1700000000, 131072, 1, 1, 17, 0, 1, 4, 0)
        blob = bytes(fake_runtime) + bytes(sqfs_header)
        self.assertEqual(release.find_squashfs_offset(blob), len(fake_runtime))

    def test_ship_vm_builds_bullseye_commands_without_hardcoded_secrets(self) -> None:
        self.assertEqual(
            ship_vm.bundle_dir_for_channel(pathlib.Path("/Volumes/HQ/VMs/artifacts"), "beta"),
            pathlib.Path("/Volumes/HQ/VMs/artifacts/rocknroll-linux-beta"),
        )
        arm = ship_vm.build_arm64_script(skip_tests=False, include_live_tests=True)
        self.assertIn("--test-threads=1", arm)
        self.assertIn("live_discover_and_connect_jitsi_endpoints", arm)
        self.assertIn("elf_static_audit.py", arm)

        x64 = ship_vm.build_x64_script()
        self.assertIn("LK_CUSTOM_WEBRTC=/webrtc-sdk/x64", x64)
        self.assertIn("PKG_CONFIG_ALLOW_CROSS=1", x64)
        self.assertIn("cxx-x64-wrapper.sh", x64)
        self.assertIn("rust-lld-x64.sh", x64)

        pkg = ship_vm.build_package_and_smoke_script(
            version="0.3.1-beta.2",
            channel="beta",
            vm_bundle_dir="/work/artifacts/rocknroll-linux-beta",
            skip_smoke=False,
            smoke_url="https://salutejazz.ru/auxdzr",
        )
        self.assertIn("--keys-dir /work/keys/linux-release", pkg)
        self.assertIn("ubuntu:24.04", pkg)
        self.assertIn("libfuse2", pkg)

        for name, script in [("arm64", arm), ("x64", x64), ("pkg", pkg)]:
            subprocess.run(["bash", "-n"], input=script, text=True, check=True)
        # Validate Python one-liner syntax directly too
        compile(ship_vm._MCP_PROBE_PY, "<mcp-probe>", "exec")


if __name__ == "__main__":
    unittest.main()
