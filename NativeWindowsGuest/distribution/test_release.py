import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import release  # noqa: E402
import ship_vm  # noqa: E402


class WindowsDistributionTests(unittest.TestCase):
    def test_velopack_and_signtool_commands(self) -> None:
        cmd = release.velopack_pack_command(
            "0.3.0",
            "win-arm64",
            "beta",
            pathlib.Path("publish"),
            pathlib.Path("out"),
        )
        self.assertIn("--packId", cmd)
        self.assertIn("RockNRoll.exe", cmd)
        self.assertIn("beta-win-arm64", cmd)

        sign = release.signtool_command(pathlib.Path("RockNRoll.exe"), cert_sha1="DEADBEEF")
        self.assertIn("/sha1", sign)
        self.assertIn("DEADBEEF", sign)

    def test_latest_inventory_schema_and_urls(self) -> None:
        inv = release.generate_latest_inventory(
            "0.3.0",
            "100",
            "stable",
            {
                "win-x64": ("RockNRoll-0.3.0-100-win-x64-Setup.exe", "A" * 64),
                "win-arm64": ("RockNRoll-0.3.0-100-win-arm64-Setup.exe", "B" * 64),
            },
        )
        self.assertEqual(inv["schemaVersion"], 1)
        self.assertEqual(inv["channel"], "stable")
        self.assertEqual(
            inv["targets"]["win-x64"]["downloadURL"],
            "https://rock.glowsoft.ru/win/releases/RockNRoll-0.3.0-100-win-x64-Setup.exe",
        )
        self.assertEqual(inv["targets"]["win-arm64"]["sha256"], "b" * 64)

    def test_ship_vm_archive_excludes_and_commands(self) -> None:
        tar_cmd = ship_vm.build_tar_command(pathlib.Path("/tmp/win-src.tar.gz"))
        self.assertIn("--exclude=._*", tar_cmd)
        self.assertIn("--exclude=CoreRust/target", tar_cmd)
        self.assertIn("CoreRust", tar_cmd)
        self.assertIn("NativeWindowsGuest", tar_cmd)

        extract_cmd = ship_vm.build_powershell_extract_command()
        self.assertIn("tar.exe -xzf", extract_cmd)
        self.assertIn("calendar.rs", extract_cmd)

        vm_cmd = ship_vm.build_vm_build_command(
            version="0.3.0",
            channel="stable",
            arch="all",
            skip_tests=False,
            include_live_tests=True,
            cert_sha1="DEADBEEF",
        )
        self.assertIn("-Version 0.3.0", vm_cmd)
        self.assertIn("-IncludeLiveTests", vm_cmd)
        self.assertIn("-CertSha1 DEADBEEF", vm_cmd)


if __name__ == "__main__":
    unittest.main()
