#!/usr/bin/env bash
set -euo pipefail

sysroot="${ROCKNROLL_AMD64_SYSROOT:-/work/webrtc/src/build/linux/debian_bullseye_amd64-sysroot}"
if [ -d "$sysroot" ] && [ "$(uname -m)" != "x86_64" ]; then
  final_args=()
  args=("$@")
  i=0
  while [ "$i" -lt "${#args[@]}" ]; do
    a="${args[$i]}"
    if [ "$a" = "-I" ] && [ $((i + 1)) -lt "${#args[@]}" ]; then
      next="${args[$((i + 1))]}"
      if [ "$next" = "/usr/include" ] || [ "$next" = "$sysroot/usr/include" ]; then
        i=$((i + 2))
        continue
      fi
    fi
    case "$a" in
      -I/usr/include|-I"$sysroot/usr/include")
        i=$((i + 1))
        continue
        ;;
    esac
    final_args+=("$a")
    i=$((i + 1))
  done
  exec clang++ --target=x86_64-unknown-linux-gnu "--sysroot=$sysroot" "${final_args[@]}"
fi
exec clang++ --target=x86_64-unknown-linux-gnu "$@"
