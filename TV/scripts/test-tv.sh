#!/bin/bash
# Offline by default. --live probes anonymous search, poster decode and episode metadata only.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ $# -gt 1 || ( $# -eq 1 && "${1:-}" != --live ) ]]; then
    echo "Usage: bash TV/scripts/test-tv.sh [--live]" >&2
    exit 2
fi
if [[ "$(uname -s)" != Darwin ]] || ! xcrun --find xcodebuild >/dev/null 2>&1; then
    echo "请在已安装 Xcode 和 tvOS 17+ 模拟器的 Mac 上运行。" >&2
    exit 1
fi

python3 TV/scripts/check-project.py
python3 TV/scripts/test-contrast.py
bash TV/scripts/test-core.sh

log="$(mktemp "${TMPDIR:-/tmp}/hongguo-tv-test.XXXXXXXX")"
device=""
bundle=""
stop_demo() {
    if [[ -n "$device" && -n "$bundle" ]]; then
        xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
    fi
    rm -f "$log"
}
trap stop_demo EXIT
# Reuse the exact tvOS simulator selected by verify-build.sh (including SIMULATOR_UDID).
bash TV/scripts/verify-build.sh --smoke | tee "$log"
device="$(awk '/^tvOS simulator [[:xdigit:]-]+$/ { print $3 }' "$log")"
[[ -n "$device" ]] || { echo "无法确定刚刚完成测试的模拟器。" >&2; exit 1; }
app=build/DerivedData/Build/Products/Debug-appletvsimulator/HongguoTV.app
bundle="$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")"

# -Demo without -SmokePlayback stays on the offline episode picker, with the default button focused.
launch="$(xcrun simctl launch --terminate-running-process "$device" "$bundle" -Demo)"
sleep 3
kill -0 "${launch##* }"
xcrun simctl io "$device" screenshot "$PWD/build/tv-controls.png"
echo "请查看 build/tv-controls.png，对比聚焦按钮和普通按钮。"
if (( $# == 0 )); then exit 0; fi

run_id="$(uuidgen)"
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
launch="$(SIMCTL_CHILD_HONGGUO_LIVE_ID="$run_id" xcrun simctl launch --terminate-running-process "$device" "$bundle" -TVLiveCheck)"
python3 - "$container/Library/Caches/tv-live.json" "$run_id" "${launch##* }" <<'PY'
import json, os, re, sys, time
from pathlib import Path

path, run_id, pid = sys.argv[1:]
output = Path("build/tv-live.json")
deadline = time.monotonic() + 150
report = {}
status = "timeout"
while time.monotonic() < deadline:
    try:
        row = json.loads(Path(path).read_bytes())
        if row.get("runID") == run_id:
            report = row
            if row.get("stage") in ("done", "cancelled"):
                status = row["stage"]
                break
    except (FileNotFoundError, json.JSONDecodeError):
        pass
    try:
        os.kill(int(pid), 0)
    except (ProcessLookupError, ValueError):
        status = "exited"
        break
    time.sleep(1)

# Export only this run's fields. Never print the raw file or a previous run's report.
result = {"status": status}
for field in ("stage", "search", "rank", "selectedBy", "cover", "detail", "source", "primaryIssue"):
    value = report.get(field, "unknown")
    result[field] = value if isinstance(value, str) and re.fullmatch(r"[a-zA-Z0-9_.-]{1,64}", value) else "invalid"
for field in ("searchCount", "searchCoverCount", "episodeCount", "announcedCount"):
    value = report.get(field, 0)
    result[field] = value if type(value) is int else 0
summary = json.dumps(result, sort_keys=True, indent=2)
output.write_text(summary + "\n", encoding="utf-8")
print(summary)
print("匿名检查结果保存在 build/tv-live.json")
if status != "done" or result["cover"] != "ok" or result["detail"] != "ok" or result["episodeCount"] <= 0:
    sys.exit("FAIL  请检查上方的阶段和错误码。")
if result["source"] == "public":
    sys.exit(f"PARTIAL  主目录失败（{result['primaryIssue']}），官网备用目录已返回 {result['episodeCount']} 集。")
if result["episodeCount"] < result["announcedCount"]:
    sys.exit(f"PARTIAL  主目录已返回 {result['episodeCount']} 集，标注 {result['announcedCount']} 集，可能包括未上线的分集。")
if result["selectedBy"] == "rank":
    sys.exit("PARTIAL  搜索没有返回可用结果，榜单首项的封面和目录均已加载。")
if result["search"] != "ok" or result["searchCount"] <= 0 or result["selectedBy"] != "search" or result["source"] != "catalogue":
    sys.exit("FAIL  搜索结果不完整。")
print("PASS  搜索返回剧集，首张封面解码成功，主目录返回分集。")
PY
