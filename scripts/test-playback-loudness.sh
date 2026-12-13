#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-playback-loudness.XXXXXX")"
trap 'if [[ -f "$test_dir/loudness" ]]; then unlink "$test_dir/loudness"; fi; rmdir "$test_dir"' EXIT
xcrun swiftc -swift-version 5 -O \
  Sources/Media/PlaybackLoudness.swift Tests/PlaybackLoudnessSelfTest.swift -o "$test_dir/loudness"
"$test_dir/loudness"
