#!/usr/bin/env python3
"""Enforce Three-Tier Static Linking Gate (DT_NEEDED == glibc <= 2.31, zero libstdc++)."""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys

ALLOWED_NEEDED = {
    "libc.so.6",
    "libm.so.6",
    "libpthread.so.0",
    "libdl.so.2",
    "librt.so.1",
    "ld-linux-x86-64.so.2",
    "ld-linux-aarch64.so.1",
}

MAX_GLIBC_VERSION = (2, 31)

NEEDED_RE = re.compile(r"\(NEEDED\)\s+Shared library:\s+\[([^\]]+)\]")
RPATH_RE = re.compile(r"\((?:RPATH|RUNPATH)\)\s+Library r(?:un)?path:\s+\[([^\]]+)\]")
GLIBC_VER_RE = re.compile(r"\bGLIBC_(\d+)\.(\d+)(?:\.(\d+))?\b")
DISALLOWED_CXX_SYM_RE = re.compile(r"\b(?:GLIBCXX|CXXABI)_[0-9.]+\b")


def parse_version_tuple(major: str, minor: str, patch: str | None = None) -> tuple[int, ...]:
    if patch is not None:
        return (int(major), int(minor), int(patch))
    return (int(major), int(minor))


def is_version_allowed(ver: tuple[int, ...], max_ver: tuple[int, ...] = MAX_GLIBC_VERSION) -> bool:
    padded_ver = ver + (0,) * max(0, len(max_ver) - len(ver))
    padded_max = max_ver + (0,) * max(0, len(ver) - len(max_ver))
    return padded_ver <= padded_max


def analyze_readelf_and_objdump(
    readelf_dynamic_output: str,
    objdump_dynamic_syms_output: str,
    max_glibc: tuple[int, ...] = MAX_GLIBC_VERSION,
) -> dict:
    needed = NEEDED_RE.findall(readelf_dynamic_output)
    disallowed_needed = [lib for lib in needed if lib not in ALLOWED_NEEDED]

    rpaths = RPATH_RE.findall(readelf_dynamic_output)
    bad_rpaths = [rp for rp in rpaths if rp not in ("$ORIGIN",)]

    glibc_versions: set[str] = set()
    disallowed_glibc: list[str] = []
    for line in objdump_dynamic_syms_output.splitlines():
        if "*UND*" not in line and "UND" not in line.split():
            # Only audit undefined imported symbols against host glibc floor.
            pass
        for major, minor, patch in GLIBC_VER_RE.findall(line):
            v_str = f"{major}.{minor}" + (f".{patch}" if patch else "")
            glibc_versions.add(v_str)
            v_tuple = parse_version_tuple(major, minor, patch or None)
            if not is_version_allowed(v_tuple, max_glibc) and v_str not in disallowed_glibc:
                disallowed_glibc.append(v_str)

    disallowed_cxx = sorted(set(DISALLOWED_CXX_SYM_RE.findall(objdump_dynamic_syms_output)))

    violations: list[str] = []
    if disallowed_needed:
        violations.append(f"Disallowed DT_NEEDED libraries: {disallowed_needed}")
    if disallowed_glibc:
        violations.append(f"GLIBC symbols exceed {max_glibc[0]}.{max_glibc[1]}: {disallowed_glibc}")
    if disallowed_cxx:
        violations.append(f"Disallowed host C++ stdlib symbols: {disallowed_cxx}")
    if bad_rpaths:
        violations.append(f"Disallowed RPATH/RUNPATH entries: {bad_rpaths}")

    return {
        "passed": not violations,
        "needed": needed,
        "disallowedNeeded": disallowed_needed,
        "glibcVersions": sorted(
            glibc_versions, key=lambda s: tuple(int(p) for p in s.split("."))
        ),
        "disallowedGlibc": disallowed_glibc,
        "disallowedCxx": disallowed_cxx,
        "rpaths": rpaths,
        "violations": violations,
    }


def audit_binary(path: pathlib.Path) -> dict:
    if not path.is_file():
        raise FileNotFoundError(f"Missing ELF binary to audit: {path}")
    readelf_out = subprocess.check_output(
        ["readelf", "-d", str(path)], text=True, stderr=subprocess.STDOUT
    )
    objdump_out = subprocess.check_output(
        ["objdump", "-T", str(path)], text=True, stderr=subprocess.STDOUT
    )
    report = analyze_readelf_and_objdump(readelf_out, objdump_out)
    report["binary"] = str(path)
    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Audit Linux ELF static linking compliance")
    parser.add_argument("binaries", nargs="+", type=pathlib.Path, help="ELF binaries to inspect")
    parser.add_argument("--json", action="store_true", help="Emit JSON report")
    args = parser.parse_args(argv)

    reports = []
    all_passed = True
    for binary in args.binaries:
        rep = audit_binary(binary)
        reports.append(rep)
        if not rep["passed"]:
            all_passed = False

    if args.json:
        print(json.dumps(reports, indent=2))
    else:
        for rep in reports:
            status = "PASS" if rep["passed"] else "FAIL"
            max_g = rep["glibcVersions"][-1] if rep["glibcVersions"] else "none"
            print(f"[{status}] {rep['binary']} (needed={rep['needed']}, max_glibc={max_g})")
            for v in rep["violations"]:
                print(f"  violation: {v}", file=sys.stderr)

    return 0 if all_passed else 1


if __name__ == "__main__":
    sys.exit(main())
