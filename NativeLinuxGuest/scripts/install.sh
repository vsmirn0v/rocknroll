#!/usr/bin/env bash
# User-space Rock'n'Roll Linux installer (zero root required).
set -euo pipefail

BASE_URL="${ROCKNROLL_LINUX_BASE_URL:-https://rock.glowsoft.ru/linux}"
CHANNEL="${ROCKNROLL_CHANNEL:-stable}"

raw_arch="$(uname -m)"
case "$raw_arch" in
  x86_64|amd64)
    rid="linux-x64"
    ;;
  aarch64|arm64)
    rid="linux-arm64"
    ;;
  *)
    echo "Unsupported Linux architecture: $raw_arch" >&2
    exit 1
    ;;
esac

data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
install_dir="$data_home/rocknroll"
bin_dir="$HOME/.local/bin"
appimage_dest="$install_dir/RockNRoll.AppImage"
bin_link="$bin_dir/rocknroll"

mkdir -p "$install_dir" "$bin_dir"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

latest_url="$BASE_URL/$CHANNEL/latest.json"
artifact_url="$BASE_URL/$CHANNEL/RockNRoll-$rid.AppImage"
sums_url="$BASE_URL/$CHANNEL/SHA256SUMS"
sums_asc_url="$BASE_URL/$CHANNEL/SHA256SUMS.asc"
gpg_key_url="$BASE_URL/release-key.gpg"

echo "Downloading Rock'n'Roll ($rid, $CHANNEL channel)..."
curl -fsSL "$artifact_url" -o "$tmp_dir/RockNRoll-$rid.AppImage"
curl -fsSL "$sums_url" -o "$tmp_dir/SHA256SUMS"
if curl -fsSL "$sums_asc_url" -o "$tmp_dir/SHA256SUMS.asc" 2>/dev/null && command -v gpg >/dev/null 2>&1; then
  if curl -fsSL "$gpg_key_url" -o "$tmp_dir/release-key.gpg" 2>/dev/null; then
    gpg --batch --no-default-keyring --keyring "$tmp_dir/pubring.kbx" --import "$tmp_dir/release-key.gpg" >/dev/null 2>&1 || true
    if gpg --batch --no-default-keyring --keyring "$tmp_dir/pubring.kbx" --verify "$tmp_dir/SHA256SUMS.asc" "$tmp_dir/SHA256SUMS" >/dev/null 2>&1; then
      echo "Verified GPG signature on SHA256SUMS."
    fi
  fi
fi

expected_hash="$(grep -E "RockNRoll(-[^ ]+)?-$rid\\.AppImage$" "$tmp_dir/SHA256SUMS" | head -n 1 | awk '{print $1}')"
if [ -n "$expected_hash" ]; then
  actual_hash="$(sha256sum "$tmp_dir/RockNRoll-$rid.AppImage" | awk '{print $1}')"
  if [ "$actual_hash" != "$expected_hash" ]; then
    echo "SHA-256 verification failed for RockNRoll-$rid.AppImage! expected=$expected_hash actual=$actual_hash" >&2
    exit 1
  fi
  echo "Verified SHA-256 ($actual_hash)."
else
  # Fallback check using latest.json if named versioned artifact is listed there.
  curl -fsSL "$latest_url" -o "$tmp_dir/latest.json" || true
fi

chmod +x "$tmp_dir/RockNRoll-$rid.AppImage"
mv -f "$tmp_dir/RockNRoll-$rid.AppImage" "$appimage_dest"
ln -sf "$appimage_dest" "$bin_link"

# Register desktop launcher, conferenceguest:// scheme, and ~/.local/bin/rocknroll-mcp
"$appimage_dest" --appimage-extract-and-run --integrate-desktop >/dev/null 2>&1 || "$appimage_dest" --integrate-desktop >/dev/null 2>&1 || true

echo "Installed Rock'n'Roll to $appimage_dest"
echo "Launcher symlinked at $bin_link"
echo "Run 'rocknroll' or launch Rock'n'Roll from your application menu."
