#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/tests
xcrun swiftc Sources/UI/PlayerGestures.swift Tests/PlayerLevelSelfTest.swift -o build/tests/player-levels
build/tests/player-levels
