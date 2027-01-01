#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Observe the host Mac independently during an Apple TV run. No device access.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "$(uname -s)" != Darwin ]]; then
    echo "Requires macOS and Swift."
    exit 2
fi
cat Sources/Media/EnhancementThermal.swift - <<'SWIFT' | xcrun --sdk macosx swift -
let clock = ProcessInfo.processInfo.systemUptime
var previous: EnhancementHeat?
var lastPrint = -10.0
print("Mac 系统热状态  ·  按 Control-C 结束")
while true {
    let elapsed = ProcessInfo.processInfo.systemUptime - clock
    let value = EnhancementHeat.system
    if value != previous || elapsed - lastPrint >= 10 {
        print(String(format: "%6.1f s  Mac  %@  %@", elapsed, value.name, value.description))
        previous = value
        lastPrint = elapsed
    }
    Thread.sleep(forTimeInterval: 0.5)
}
SWIFT
