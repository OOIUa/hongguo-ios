#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-recent-frames.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 5 -O -suppress-warnings \
  Sources/Core/Models.swift Sources/Core/HGCrypto.swift Sources/UI/RecentFeedFrames.swift \
  Sources/Media/MP4Processor.swift Tests/ProgressiveFixture.swift Tests/RecentFeedFramesSelfTest.swift \
  -lz -o "$test_dir/recent-frames"
"$test_dir/recent-frames"
