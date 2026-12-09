#!/usr/bin/env bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
arch="${ARCH:-$(uname -m)}"
stage="$(mktemp -d "${TMPDIR:-/tmp}/superclipboard-tests.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

swiftc -swift-version 5 -warnings-as-errors -target "${arch}-apple-macosx14.0" \
  -parse-as-library \
  -framework AppKit -framework SwiftUI -framework Carbon -framework CoreImage \
  -framework AVFoundation -framework Network -framework NaturalLanguage -lsqlite3 \
  "$project/Sources/Models.swift" \
  "$project/Sources/QRCodeHelper.swift" \
  "$project/Sources/RichMediaExtractor.swift" \
  "$project/Sources/VideoDownloadWatcher.swift" \
  "$project/Sources/DatabaseManager.swift" \
  "$project/Sources/LanSyncHTTP.swift" \
  "$project/Sources/LanSyncServer.swift" \
  "$project/Tests/SuperClipboardTests.swift" \
  -o "$stage/SuperClipboardTests"

"$stage/SuperClipboardTests"
