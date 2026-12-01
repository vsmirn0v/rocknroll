import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import rebuild_win_sdk  # noqa: E402


class WindowsSdkContractTests(unittest.TestCase):
    def test_gn_args_enforce_no_custom_libcxx_and_h264(self) -> None:
        for arch in ("x64", "arm64"):
            args = rebuild_win_sdk.gn_args_for(arch)
            self.assertIn('target_os = "win"', args)
            self.assertIn(f'target_cpu = "{arch}"', args)
            self.assertIn("use_custom_libcxx = false", args)
            self.assertIn("proprietary_codecs = true", args)

    def test_verify_source_archive_fails_closed_on_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bad = pathlib.Path(tmp) / "source.tar.gz"
            bad.write_bytes(b"corrupt")
            with self.assertRaises(RuntimeError):
                rebuild_win_sdk.verify_source_archive(bad)

    def test_build_evidence_requires_all_gate_exports(self) -> None:
        with self.assertRaises(RuntimeError):
            rebuild_win_sdk.build_evidence("x64", "abc", ["lk_rtc_application_capture_state"])
        ev = rebuild_win_sdk.build_evidence("arm64", "abc", rebuild_win_sdk.REQUIRED_EXPORTS)
        self.assertEqual(ev["commit"], rebuild_win_sdk.PINNED_COMMIT)
        self.assertEqual(ev["arch"], "arm64")

    def test_sdk_lockfile_is_verified_and_patches_exist(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        lock_path = repo_root / "Dependencies" / "native-windows" / "sdk.lock.json"
        result = rebuild_win_sdk.verify_lockfile(lock_path, repo_root=repo_root)
        self.assertEqual(result["commit"], rebuild_win_sdk.PINNED_COMMIT)
        self.assertEqual(sorted(result["targets"]), ["win-arm64", "win-x64"])


if __name__ == "__main__":
    unittest.main()
