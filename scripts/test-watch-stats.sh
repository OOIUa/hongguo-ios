#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-watch-stats.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 5 -strict-concurrency=targeted \
  Sources/Core/WatchStats.swift Sources/Core/WatchTimeTracker.swift Sources/Core/CacheStorage.swift Tests/WatchStatsSelfTest.swift \
  -o "$test_dir/watch-stats"
TZ=Asia/Shanghai "$test_dir/watch-stats"
TZ=America/New_York "$test_dir/watch-stats" --check-timer
