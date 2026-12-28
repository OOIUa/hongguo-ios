#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-progress-uploads.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 5 Sources/Core/Models.swift Sources/Account/ProgressUploadQueue.swift \
    Tests/ProgressUploadQueueSelfTest.swift -o "$test_dir/progress-uploads"
"$test_dir/progress-uploads"
