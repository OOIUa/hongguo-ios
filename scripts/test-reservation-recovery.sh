#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-reservation-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 5 Sources/Core/Models.swift Sources/Networking/ProtocolJSON.swift \
    Sources/Networking/ReservationLookup.swift Sources/Account/AccountRules.swift \
    Sources/Account/ReservationLibrary.swift Sources/Account/AccountRecovery.swift \
    Tests/ReservationRecoverySelfTest.swift -o "$test_dir/reservations"
"$test_dir/reservations"
