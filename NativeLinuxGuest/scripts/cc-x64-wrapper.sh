#!/usr/bin/env bash
set -euo pipefail

sysroot="${ROCKNROLL_AMD64_SYSROOT:-/work/webrtc/src/build/linux/debian_bullseye_amd64-sysroot}"
if [ -d "$sysroot" ] && [ "$(uname -m)" != "x86_64" ]; then
  exec clang --target=x86_64-unknown-linux-gnu "--sysroot=$sysroot" "$@"
fi
exec clang --target=x86_64-unknown-linux-gnu "$@"
