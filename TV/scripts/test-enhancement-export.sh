#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Usage: bash TV/scripts/test-enhancement-export.sh [clear|ai|smooth] [1|2]
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "$(uname -s)" != Darwin ]] || (( $(sw_vers -productVersion | cut -d. -f1) < 26 )); then
    echo "INCONCLUSIVE  Requires macOS 26+ and Xcode 26+"
    exit 2
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
MACOSX_DEPLOYMENT_TARGET=26.0 xcrun --sdk macosx swiftc -swift-version 5 -O -parse-as-library \
    Sources/Media/{UpscalePlan,PlaybackUpscaler,ClarityKernels,MetalClarityFilter,EnhancementMode,EnhancementThermal,EnhancementExport,TilePlan,TiledUpscaler}.swift \
    TV/Tests/ExportSmoke.swift -o "$tmp/check"
TMPDIR="$tmp" "$tmp/check" "${1:-clear}" "${2:-1}" TV/Resources/Bench{Tall,Wide}{540,720,1080}.mp4
