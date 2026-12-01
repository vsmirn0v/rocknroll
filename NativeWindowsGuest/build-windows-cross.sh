#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="/opt/homebrew/opt/dotnet@8/bin:/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld/bin:$PATH"
export DOTNET_ROOT="${DOTNET_ROOT:-/opt/homebrew/opt/dotnet@8/libexec}"

XWIN_CACHE="${XWIN_CACHE_DIR:-$HOME/Library/Caches/cargo-xwin/xwin}"

# Translate `/imsvc` -> `-isystem` when `ring` invokes GNU-style `clang` on aarch64-pc-windows-msvc.
SHIM_DIR="$(mktemp -d)"
trap 'rm -rf "$SHIM_DIR"' EXIT
cat > "$SHIM_DIR/clang" <<'EOF'
#!/usr/bin/env bash
args=()
for a in "$@"; do
  if [[ "$a" == "/imsvc" ]]; then
    args+=("-isystem")
  else
    args+=("$a")
  fi
done
exec clang "${args[@]}"
EOF
chmod +x "$SHIM_DIR/clang"

# 1. Cross-compile CoreRust PE binaries (x64 & ARM64)
PATH="$SHIM_DIR:$PATH" cargo xwin build --manifest-path "$ROOT_DIR/CoreRust/Cargo.toml" \
  --release --target x86_64-pc-windows-msvc -p rocknroll-ffi -p rocknroll-mcp-bin -p rock-voice-worker
PATH="$SHIM_DIR:$PATH" cargo xwin build --manifest-path "$ROOT_DIR/CoreRust/Cargo.toml" \
  --release --target aarch64-pc-windows-msvc -p rocknroll-ffi -p rocknroll-mcp-bin -p rock-voice-worker

# 2. Regenerate UniFFI C# bindings from host shared library
"$ROOT_DIR/NativeWindowsGuest/generate-bindings.sh"

# 3. Cross-compile RockNRoll.MediaBridge.dll (x64 & ARM64)
SRC="$ROOT_DIR/NativeWindowsGuest/RockNRoll.MediaBridge"
for ARCH in x86_64 aarch64; do
  if [[ "$ARCH" == "x86_64" ]]; then
    PLAT="x64"; XWIN_ARCH="x86_64"; MACHINE="X64"
  else
    PLAT="ARM64"; XWIN_ARCH="aarch64"; MACHINE="ARM64"
  fi
  OUT="$SRC/bin/${PLAT}/Release"
  OBJ="$SHIM_DIR/obj-${PLAT}"
  mkdir -p "$OUT" "$OBJ"
  clang-cl --target=${ARCH}-pc-windows-msvc /nologo /c /O2 /MD /std:c++20 /W4 \
    /DROCKNROLL_MEDIABRIDGE_EXPORTS /D_WINDOWS /D_USRDLL /DUNICODE /D_UNICODE \
    /imsvc "${XWIN_CACHE}/crt/include" \
    /imsvc "${XWIN_CACHE}/sdk/include/ucrt" \
    /imsvc "${XWIN_CACHE}/sdk/include/um" \
    /imsvc "${XWIN_CACHE}/sdk/include/shared" \
    /imsvc "${XWIN_CACHE}/sdk/include/winrt" \
    /Fo"${OBJ}/" \
    "${SRC}/D3D11VideoRenderer.cpp" \
    "${SRC}/WasapiAudioBridge.cpp" \
    "${SRC}/WgcScreenCapture.cpp" \
    "${SRC}/HidTelephonyMute.cpp"
  lld-link /NOLOGO /DLL /MACHINE:${MACHINE} \
    /OUT:"${OUT}/RockNRoll.MediaBridge.dll" \
    /IMPLIB:"${OUT}/RockNRoll.MediaBridge.lib" \
    /LIBPATH:"${XWIN_CACHE}/crt/lib/${XWIN_ARCH}" \
    /LIBPATH:"${XWIN_CACHE}/sdk/lib/ucrt/${XWIN_ARCH}" \
    /LIBPATH:"${XWIN_CACHE}/sdk/lib/um/${XWIN_ARCH}" \
    "${OBJ}/D3D11VideoRenderer.obj" \
    "${OBJ}/WasapiAudioBridge.obj" \
    "${OBJ}/WgcScreenCapture.obj" \
    "${OBJ}/HidTelephonyMute.obj" \
    d3d11.lib dxgi.lib d2d1.lib mfplat.lib mf.lib ole32.lib mmdevapi.lib hid.lib user32.lib kernel32.lib
done

# 4. Run live C# <-> Rust interop tests
dotnet test "$ROOT_DIR/NativeWindowsGuest/RockNRoll.Core.Tests/RockNRoll.Core.Tests.csproj" --verbosity normal
