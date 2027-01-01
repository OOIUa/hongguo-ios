#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Run from any directory on a Mac. The test uses synthetic NV12 surfaces only.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "$(uname -s)" != Darwin ]] || (( $(sw_vers -productVersion | cut -d. -f1) < 13 )); then
    echo "INCONCLUSIVE  macOS 13+ with a Metal device is required"
    exit 2
fi
if ! xcrun --sdk macosx --find swiftc >/dev/null 2>&1; then
    echo "INCONCLUSIVE  Install Xcode or the Command Line Tools for Swift"
    exit 2
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
MACOSX_DEPLOYMENT_TARGET=13.0 xcrun --sdk macosx swiftc -swift-version 5 -O -parse-as-library \
    Sources/Media/ClarityKernels.swift Sources/Media/MetalClarityFilter.swift TV/Tests/MetalClaritySmoke.swift \
    -framework Metal -framework CoreVideo -framework IOSurface -o "$tmp/check"
"$tmp/check"
