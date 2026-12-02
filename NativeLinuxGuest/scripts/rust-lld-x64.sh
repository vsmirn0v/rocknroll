#!/usr/bin/env bash
set -euo pipefail

sysroot="${ROCKNROLL_AMD64_SYSROOT:-/work/webrtc/src/build/linux/debian_bullseye_amd64-sysroot}"
cmd=("clang" "--target=x86_64-unknown-linux-gnu" "-fuse-ld=lld" "-Wl,--as-needed")
if [ -d "$sysroot" ] && [ "$(uname -m)" != "x86_64" ]; then
  cmd+=("--sysroot=$sysroot")
  if [ -d /opt/amd64-gcc-lib ]; then
    cmd+=("-L/opt/amd64-gcc-lib")
  fi
  if [ -d "$sysroot/usr/lib/gcc/x86_64-linux-gnu/10" ]; then
    cmd+=("-L$sysroot/usr/lib/gcc/x86_64-linux-gnu/10")
  fi
fi

for arg in "$@"; do
  if [ "$arg" = "-lgcc_s" ]; then
    cmd+=("-Wl,-Bstatic" "-lgcc_eh" "-lgcc" "-Wl,-Bdynamic")
  else
    cmd+=("$arg")
  fi
done

exec "${cmd[@]}"
