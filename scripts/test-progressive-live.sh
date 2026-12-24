#!/bin/bash
set -euo pipefail
if [[ "${1:-}" != "--live" ]]; then
  echo "Usage: $0 --live [--simulator=<booted-UDID>] [--preload-only|--tab-v5-only|--album=<series-id>] [--episode=<id> ...]"
  exit 2
fi
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-progressive-live.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
cd "$project_dir"
sdk=macosx
compile_args=(-swift-version 5 -O -suppress-warnings)
run_args=()
for option in "$@"; do
  if [[ "$option" == --simulator=* ]]; then
    device="${option#--simulator=}"
    [[ -n "$device" ]] || exit 2
    sdk=iphonesimulator
  else
    run_args+=("$option")
  fi
done
if [[ "$sdk" == iphonesimulator ]]; then
  compile_args+=(-sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "$(uname -m)-apple-ios17.0-simulator")
fi
xcrun --sdk "$sdk" swiftc "${compile_args[@]}" \
  Sources/Core/Models.swift Sources/Core/HGCrypto.swift Sources/Networking/*.swift Sources/Media/*.swift \
  Tests/LiveProgressiveSmoke.swift -lz -o "$test_dir/progressive-live"
if [[ "$sdk" == iphonesimulator ]]; then
  xcrun simctl spawn "$device" "$test_dir/progressive-live" "${run_args[@]}" "$project_dir/Sources/Networking"
else
  "$test_dir/progressive-live" "${run_args[@]}" "$project_dir/Sources/Networking"
fi
