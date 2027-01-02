#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-danmaku-view.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun --sdk iphonesimulator swiftc -swift-version 5 -j 4 \
  -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target "$(uname -m)-apple-ios16.0-simulator" \
  Sources/Core/Models.swift Sources/Core/HGCrypto.swift Sources/Media/MP4Processor.swift Sources/Networking/*.swift \
  Sources/Danmaku/Danmaku{Emoji,EmojiPack,Loader,Prefs,Repository,View}.swift Tests/DanmakuViewSelfTest.swift \
  -lz -o "$test_dir/danmaku-view"
xcrun simctl spawn "${1:-booted}" "$test_dir/danmaku-view" "$PWD/Sources/Networking"
