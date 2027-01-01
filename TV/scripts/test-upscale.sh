#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Optional. Requires macOS 26 and Xcode 26 or newer. Uses local silent test movies only.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "$(uname -s)" != Darwin ]] || (( $(sw_vers -productVersion | cut -d. -f1) < 26 )); then
    echo "INCONCLUSIVE  macOS 26+ is required to run VideoToolbox"
    exit 2
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
MACOSX_DEPLOYMENT_TARGET=26.0 xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library \
    Sources/Media/{UpscalePlan,PlaybackUpscaler,ClarityKernels,MetalClarityFilter,EnhancementMode,EnhancementThermal,EnhancementExport,TilePlan,TiledUpscaler}.swift TV/Tests/UpscaleSmoke.swift \
    -framework AVFoundation -framework CoreVideo -framework CoreMedia -framework VideoToolbox \
    -o "$tmp/check"
"$tmp/check" TV/Resources/DemoWide.mp4 TV/Resources/DemoTall.mp4
