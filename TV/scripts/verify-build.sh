#!/bin/bash
# Unsigned builds only. --smoke installs to a tvOS simulator and never to a physical device.
set -euo pipefail
cd "$(dirname "$0")/../.."
smoke=0
both=0
device_build=1
simulator_build=1
usage() {
    echo "Usage: bash TV/scripts/verify-build.sh [--both | --device-only | --simulator-only] [--smoke]" >&2
    exit 2
}
for option in "$@"; do
    case "$option" in
        --smoke) smoke=1 ;;
        --both) both=1 ;;
        --device-only) simulator_build=0 ;;
        --simulator-only) device_build=0 ;;
        *) usage ;;
    esac
done
if (( (!simulator_build && (smoke || !device_build)) || (both && (!device_build || !simulator_build)) )); then usage; fi
if [[ "$(uname -s)" != Darwin ]] || ! xcrun --find xcodebuild >/dev/null 2>&1; then
    echo "需要安装完整 Xcode 的 Mac。请先在 Xcode 设置中选择 Command Line Tools。" >&2
    exit 1
fi
sdks=()
if ((device_build)); then sdks+=(appletvos); fi
if ((simulator_build)); then sdks+=(appletvsimulator); fi
if ((both)); then sdks+=(iphoneos); fi
for sdk in "${sdks[@]}"; do
    if ! xcrun --sdk "$sdk" --show-sdk-path >/dev/null 2>&1; then
        echo "缺少 $sdk。请在 Xcode 的 Components 中安装相应平台支持。" >&2
        exit 1
    fi
done
if ((both)); then
    python3 - "$(xcrun --sdk iphoneos --show-sdk-version)" <<'PYTHON'
import json, sys
from pathlib import Path
required = json.loads(Path("Configuration/Release.json").read_text())["minimumBuildSDK"]
def version(text):
    return tuple(int(n) for n in text.split("."))
if version(sys.argv[1]) < version(required):
    sys.exit(f"iOS 构建需要 SDK {required} 或更高版本。当前版本为 {sys.argv[1]}。")
PYTHON
fi

out="$PWD/build"
derived="$out/DerivedData"
mkdir -p "$out"
plutil -lint Hongguo.xcodeproj/project.pbxproj
build_for() {
    local sdk="$1" configuration="$2" platform="$3" expected="$4" product="$5" family="$6"
    local app="$derived/Build/Products/$configuration-$sdk/$product.app"
    xcrun xcodebuild -project Hongguo.xcodeproj -scheme "$product" -derivedDataPath "$derived" \
        -configuration "$configuration" -sdk "$sdk" -destination "generic/platform=$platform" \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' ONLY_ACTIVE_ARCH=NO build
    test -x "$app/$product"
    local plist="$app/Info.plist"
    plutil -lint "$plist"
    [[ "$(plutil -extract CFBundleSupportedPlatforms.0 raw "$plist")" == "$expected" ]]
    [[ "$(plutil -extract UIDeviceFamily.0 raw "$plist")" == "$family" ]]
    echo "PASS $platform • $app"
}
if ((simulator_build)); then build_for appletvsimulator Debug 'tvOS Simulator' AppleTVSimulator HongguoTV 3; fi
if ((device_build)); then build_for appletvos Release tvOS AppleTVOS HongguoTV 3; fi
if ((both)); then build_for iphoneos Release iOS iPhoneOS Hongguo 1; fi
if ((!smoke)); then exit 0; fi

# Match available tvOS devices explicitly to avoid accidentally installing on another platform.
device="$(xcrun simctl list devices available -j | python3 -c '
import json, os, sys
preferred = os.environ.get("SIMULATOR_UDID", "").upper()
matches = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if ".tvOS-" not in runtime:
        continue
    version = tuple(int(v) for v in runtime.split(".tvOS-")[-1].split("-") if v.isdigit())
    if version < (17,):
        continue
    for d in devices:
        if preferred and d["udid"].upper() != preferred:
            continue
        matches.append((d["state"] == "Booted", version, "4K" in d["name"], d["udid"]))
if not matches:
    sys.exit("找不到可用的 tvOS 17+ 模拟器。请安装运行时并检查 SIMULATOR_UDID。")
print(max(matches)[-1])
')"
app="$derived/Build/Products/Debug-appletvsimulator/HongguoTV.app"
bundle="$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")"
echo "tvOS simulator $device"
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
run_id="$(uuidgen)"
launch="$(SIMCTL_CHILD_HONGGUO_SMOKE_ID="$run_id" xcrun simctl launch --terminate-running-process "$device" "$bundle" -Demo -SmokePlayback)"
echo "$launch"
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
# A launch alone doesn't prove AVPlayer decoded a frame or automatic advance worked.
# Wait for a fresh second-clip progress marker, allowing for asynchronous defaults flush.
status=0
python3 - "$container/Library/Preferences/$bundle.plist" "$run_id" "${launch##* }" <<'PY' || status=$?
import os, plistlib, sys, time
from pathlib import Path

file, expected, pid = sys.argv[1:]
deadline = time.monotonic() + 90
while time.monotonic() < deadline:
    try:
        os.kill(int(pid), 0)
    except (ProcessLookupError, ValueError):
        sys.exit('模拟器应用进程已退出，或进程标识无效。')
    try:
        if plistlib.loads(Path(file).read_bytes()).get('smoke.playing') == expected:
            print('PASS  Apple TV 本地测试片已连播到第二段并报告播放进度。')
            break
    except (FileNotFoundError, plistlib.InvalidFileException):
        pass
    time.sleep(1)
else:
    sys.exit('90 秒内未检测到第二段播放进度，请检查模拟器和调试日志。')
PY
if ((status)); then
    xcrun simctl io "$device" screenshot "$out/smoke-failure.png" || true
else
    xcrun simctl io "$device" screenshot "$out/smoke.png"
fi
xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
exit "$status"
