#!/usr/bin/env bash
set -euo pipefail

cmd=("clang" "--target=aarch64-unknown-linux-gnu" "-fuse-ld=lld" "-Wl,--as-needed")
if [ -n "${ROCKNROLL_ARM64_SYSROOT:-}" ] && [ -d "${ROCKNROLL_ARM64_SYSROOT}" ]; then
  cmd+=("--sysroot=${ROCKNROLL_ARM64_SYSROOT}")
fi

for arg in "$@"; do
  if [ "$arg" = "-lgcc_s" ]; then
    cmd+=("-Wl,-Bstatic" "-lgcc_eh" "-lgcc" "-Wl,-Bdynamic")
  else
    cmd+=("$arg")
  fi
done

exec "${cmd[@]}"
