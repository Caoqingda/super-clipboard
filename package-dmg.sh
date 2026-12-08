#!/usr/bin/env bash
set -euo pipefail

# Build a clean, redistributable macOS DMG installer (ad-hoc signed for universal local install)
dir="$(cd "$(dirname "$0")" && pwd)"
release_dir="$dir/releases"
dmg_path="$release_dir/超级剪贴板-macOS-arm64.dmg"
stage="$(mktemp -d "${TMPDIR:-/tmp}/superclipboard-dmg.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

mkdir -p "$release_dir"
app_src="/Applications/超级剪贴板.app"

if [[ ! -d "$app_src" ]]; then
  echo "Building app first via build.sh..."
  CODESIGN_IDENTITY="-" bash "$dir/build.sh"
fi

dmg_root="$stage/dmg-root"
mkdir -p "$dmg_root"
ditto "$app_src" "$dmg_root/超级剪贴板.app"
# Re-sign the distributable copy with ad-hoc signature so other Macs don't require author's private root cert
codesign --force --deep --sign - "$dmg_root/超级剪贴板.app"
codesign --verify --strict "$dmg_root/超级剪贴板.app"
ln -s /Applications "$dmg_root/Applications"

rm -f "$dmg_path"
hdiutil create \
  -volname "超级剪贴板" \
  -srcfolder "$dmg_root" \
  -ov \
  -format UDZO \
  "$dmg_path" >/dev/null

ls -lh "$dmg_path"
echo "✅ Packaged $dmg_path"
