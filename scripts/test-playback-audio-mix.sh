#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-playback-audio-mix.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 5 -O -suppress-warnings \
  Sources/Media/PlaybackLoudness.swift Sources/Media/PlaybackAudioMix.swift \
  Tests/PlaybackAudioMixSelfTest.swift -o "$test_dir/playback-audio-mix"
"$test_dir/playback-audio-mix" "$test_dir"
