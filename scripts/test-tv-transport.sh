#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-tv.XXXXXX")"
trap 'rm -rf "$dir"' EXIT
xcrun swiftc -swift-version 5 Sources/Core/TVTransport.swift Sources/UI/TVMediaServer.swift Tests/TVTransportTests.swift -o "$dir/tests"
"$dir/tests"
