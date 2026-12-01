#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR/CoreRust"

cargo build --release -p rocknroll-ffi

if [[ "$(uname -s)" == "Darwin" ]]; then
  LIB_PATH="target/release/librocknroll_core.dylib"
elif [[ "$(uname -s)" == "Linux" ]]; then
  LIB_PATH="target/release/librocknroll_core.so"
else
  LIB_PATH="target/release/rocknroll_core.dll"
fi

mkdir -p ../NativeWindowsGuest/RockNRoll.WinUI/Interop/Generated
uniffi-bindgen-cs --library --no-format \
  --config uniffi.toml \
  --crate rocknroll_core \
  --out-dir ../NativeWindowsGuest/RockNRoll.WinUI/Interop/Generated \
  "$LIB_PATH"
