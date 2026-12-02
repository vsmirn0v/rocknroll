import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import elf_static_audit  # noqa: E402


class ElfStaticAuditTests(unittest.TestCase):
    def test_accepts_glibc_231_only_elf(self) -> None:
        readelf = """
 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libpthread.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libdl.so.2]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [ld-linux-aarch64.so.1]
"""
        objdump = """
0000000000000000      DF *UND*  0000000000000000  GLIBC_2.17  memcpy
0000000000000000      DF *UND*  0000000000000000  GLIBC_2.28  fcntl64
0000000000000000      DF *UND*  0000000000000000  GLIBC_2.31  pthread_clockjoin_np
"""
        report = elf_static_audit.analyze_readelf_and_objdump(readelf, objdump)
        self.assertTrue(report["passed"], report)
        self.assertEqual(report["glibcVersions"], ["2.17", "2.28", "2.31"])

    def test_rejects_host_libs_high_glibc_libstdcxx_and_rpath(self) -> None:
        readelf = """
 0x0000000000000001 (NEEDED)             Shared library: [libgtk-4.so.1]
 0x0000000000000001 (NEEDED)             Shared library: [libstdc++.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [/home/builder/lib]
"""
        objdump = """
0000000000000000      DF *UND*  0000000000000000  GLIBC_2.34  __libc_start_main
0000000000000000      DF *UND*  0000000000000000  GLIBCXX_3.4.30 _ZSt28__throw_bad_array_new_lengthv
"""
        report = elf_static_audit.analyze_readelf_and_objdump(readelf, objdump)
        self.assertFalse(report["passed"])
        self.assertEqual(report["disallowedNeeded"], ["libgtk-4.so.1", "libstdc++.so.6"])
        self.assertEqual(report["disallowedGlibc"], ["2.34"])
        self.assertEqual(report["disallowedCxx"], ["GLIBCXX_3.4.30"])
        self.assertEqual(report["rpaths"], ["/home/builder/lib"])


if __name__ == "__main__":
    unittest.main()
