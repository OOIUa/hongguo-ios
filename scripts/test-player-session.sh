#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-player-session.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 5 -O -suppress-warnings \
  Sources/Core/Models.swift Sources/Core/HGCrypto.swift Sources/Core/LibraryStore.swift \
  Sources/Core/WatchTimeTracker.swift Tests/WatchTimeTrackerSelfTest.swift \
  Sources/Networking/ProtocolJSON.swift Sources/Networking/RelatedWorks.swift Sources/Account/AccountRules.swift Sources/UI/SleepTimer.swift Sources/UI/PlayerSession.swift \
  Sources/UI/RecommendationPreloads.swift Sources/UI/RecentFeedFrames.swift Sources/UI/PlaybackSound.swift \
  Sources/Media/{EpisodeBuffer,UpscalePlan,PlaybackUpscaler,ClarityKernels,MetalClarityFilter,PlaybackBufferPolicy,EnhancementMode,EnhancementThermal,EnhancementQueue,EnhancementExport,TilePlan,TiledUpscaler}.swift Sources/Media/PlaybackLoudness.swift Sources/Media/PlaybackAudioMix.swift \
  Sources/UI/FeedPreview.swift Sources/Media/MP4Processor.swift Tests/ProgressiveFixture.swift Tests/PlayerSessionSelfTest.swift \
  -lz -o "$test_dir/player-session"
"$test_dir/player-session"
