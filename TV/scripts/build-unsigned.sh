#!/bin/bash
# Generate a device package locally. No provisioning profiles or account access required.
set -euo pipefail
cd "$(dirname "$0")/../.."
bash TV/scripts/verify-build.sh --device-only
app="$PWD/build/DerivedData/Build/Products/Release-appletvos/HongguoTV.app"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Info.plist")"
[[ "$version" =~ ^[0-9]+([.][0-9]+){0,2}$ ]] || { echo "异常版本号 $version" >&2; exit 1; }
name="HongguoTV-$version-unsigned.ipa"
mkdir -p dist
staging="$(mktemp -d "$PWD/build/tv-ipa.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/Payload"
ditto --norsrc "$app" "$staging/Payload/HongguoTV.app"
(cd "$staging" && COPYFILE_DISABLE=1 /usr/bin/zip -qry "$name" Payload)
python3 TV/scripts/verify-ipa.py "$staging/$name" | tee "$staging/$name.json"
(cd "$staging" && shasum -a 256 "$name" > "$name.sha256")
mv "$staging/$name" "$staging/$name.sha256" "$staging/$name.json" dist/
echo "已生成 $PWD/dist/$name。安装到 Apple TV 前仍需签名。"
