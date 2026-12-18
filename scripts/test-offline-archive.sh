#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-offline-archive.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT
cd "$project_dir"
xcrun swiftc -swift-version 5 Sources/Core/Models.swift Sources/Core/OfflineArchive.swift \
    Tests/OfflineArchiveTests.swift -o "$work_dir/archive-tests"
"$work_dir/archive-tests" write "$work_dir"
"$work_dir/archive-tests" restart "$work_dir"
