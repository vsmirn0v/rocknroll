import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import rebuild_linux_sdk  # noqa: E402


class LinuxSdkContractTests(unittest.TestCase):
    def test_gn_args_enforce_hermetic_libcxx_pipewire_dlopen_and_codecs(self) -> None:
        for arch in ("x64", "arm64"):
            args = rebuild_linux_sdk.gn_args_for(arch)
            self.assertIn('target_os = "linux"', args)
            self.assertIn(f'target_cpu = "{arch}"', args)
            self.assertIn("use_custom_libcxx = true", args)
            self.assertIn("rtc_link_pipewire = false", args)
            self.assertIn("rtc_dlopen_pulse = true", args)
            self.assertIn("proprietary_codecs = true", args)

    def test_verify_source_archive_fails_closed_on_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bad = pathlib.Path(tmp) / "source.tar.gz"
            bad.write_bytes(b"corrupt")
            with self.assertRaises(RuntimeError):
                rebuild_linux_sdk.verify_source_archive(bad)

    def test_build_evidence_requires_gate_and_libcxx_exports(self) -> None:
        with self.assertRaises(RuntimeError):
            rebuild_linux_sdk.build_evidence("x64", "abc", ["lk_rtc_application_capture_state"])
        ev = rebuild_linux_sdk.build_evidence("arm64", "abc", rebuild_linux_sdk.REQUIRED_EXPORTS)
        self.assertEqual(ev["commit"], rebuild_linux_sdk.PINNED_COMMIT)
        self.assertEqual(ev["glibcBaseline"], "2.31")

    def test_patch_stack_files_exist(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        for rel in rebuild_linux_sdk.PATCH_STACK:
            self.assertTrue((repo_root / rel).is_file(), f"Missing patch: {rel}")


if __name__ == "__main__":
    unittest.main()
