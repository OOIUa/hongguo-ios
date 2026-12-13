#!/bin/bash
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$TASK_ROOT"
mkdir -p build dist
TASK_VERSION="$(/usr/bin/python3 -c 'import json; print(json.load(open("Configuration/Release.json"))["version"])')"
if [[ -n "${1:-}" ]]; then
    python3 scripts/generate-feeds.py --tag "$1" --config-only >/dev/null
    TASK_VERSION="${1#v}"
fi
# iPhone Duo shows apps linked against an older SDK letterboxed at classic iPhone size on its inner display.
TASK_MIN_SDK="$(/usr/bin/python3 -c 'import json; print(json.load(open("Configuration/Release.json"))["minimumBuildSDK"])')"
TASK_SDK="$(/usr/bin/xcrun --sdk iphoneos --show-sdk-version)"
if ! /usr/bin/python3 -c 'import sys; v=lambda s: tuple(int(x) for x in s.split(".")); sys.exit(v(sys.argv[1]) < v(sys.argv[2]))' "$TASK_SDK" "$TASK_MIN_SDK"; then
    printf 'iOS SDK %s is older than %s; select an Xcode with iOS SDK %s or later (DEVELOPER_DIR) so iPhone Duo runs the app natively.\n' "$TASK_SDK" "$TASK_MIN_SDK" "$TASK_MIN_SDK" >&2
    exit 1
fi
/usr/bin/python3 scripts/generate_project.py
if ! /usr/bin/xcodebuild -project Hongguo.xcodeproj -scheme Hongguo \
    -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
    -derivedDataPath "$TASK_ROOT/build/DerivedData" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' \
    build > build/release-build.log 2>&1; then
    tail -100 build/release-build.log
    exit 1
fi
TASK_APP="$TASK_ROOT/build/DerivedData/Build/Products/Release-iphoneos/Hongguo.app"
TASK_PACKAGE="$(mktemp -d "$TASK_ROOT/build/package.XXXXXX")"
trap 'rm -rf "$TASK_PACKAGE"' EXIT
mkdir -p "$TASK_PACKAGE/Payload"
/usr/bin/ditto "$TASK_APP" "$TASK_PACKAGE/Payload/Hongguo.app"
TASK_IPA="$TASK_ROOT/dist/Hongguo-iOS-$TASK_VERSION-unsigned.ipa"
TASK_ZIP_TMP="$TASK_PACKAGE/package.zip"
(cd "$TASK_PACKAGE" && COPYFILE_DISABLE=1 /usr/bin/zip -qry "$TASK_ZIP_TMP" Payload)
mv "$TASK_ZIP_TMP" "$TASK_IPA"
(cd "$TASK_ROOT/dist" && /usr/bin/shasum -a 256 "$(basename "$TASK_IPA")" > "$(basename "$TASK_IPA").sha256")
/usr/bin/python3 scripts/verify-ipa.py "$TASK_IPA"
printf 'Unsigned iPhone IPA: %s\n' "$TASK_IPA"
printf 'Build log: %s/build/release-build.log\n' "$TASK_ROOT"
