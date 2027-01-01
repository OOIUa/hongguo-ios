#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-tv.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 -parse-as-library \
  Sources/Media/{EpisodeBuffer,UpscalePlan,PlaybackBufferPolicy,EnhancementMode,EnhancementThermal,EnhancementQueue,TilePlan}.swift Sources/Core/Models.swift Sources/Account/AccountRules.swift \
  Sources/Networking/{ProtocolJSON,WebsiteCatalog}.swift TV/Sources/Core/*.swift \
  TV/Tests/{EpisodeBufferTests,UpscalePlanTests,PlaybackBufferPolicyTests,EnhancementQueueTests,EnhancementSpeedTests,EnhancementThermalTests,EnhancementStatusTests,TilePlanTests}.swift TV/Tests/CoreTests.swift TV/Tests/NetworkTests.swift -o "$tmp/tv-core"
"$tmp/tv-core"
