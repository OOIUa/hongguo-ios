#!/bin/bash
# Optional regeneration only. The project already includes the compiled-size PNGs.
# ImageMagick 7 places the unmodified upstream mark on standard tvOS canvases.
set -euo pipefail
cd "$(dirname "$0")/../Resources"
command -v magick >/dev/null || { echo 'Requires ImageMagick 7 (magick)' >&2; exit 1; }
catalog=TVAssets.xcassets
brand="$catalog/Brand Assets.brandassets"
ivory='#fff9f6'
info='"info": {"author": "xcode", "version": 1}'
mkdir -p "$brand"
printf '{%s}\n' "$info" > "$catalog/Contents.json"
cat > "$brand/Contents.json" <<JSON
{
  $info,
  "assets": [
    {"filename":"App Icon - App Store.imagestack", "idiom":"tv", "role":"primary-app-icon", "size":"1280x768"},
    {"filename":"App Icon.imagestack", "idiom":"tv", "role":"primary-app-icon", "size":"400x240"},
    {"filename":"Top Shelf Image Wide.imageset", "idiom":"tv", "role":"top-shelf-image-wide", "size":"2320x720"},
    {"filename":"Top Shelf Image.imageset", "idiom":"tv", "role":"top-shelf-image", "size":"1920x720"}
  ]
}
JSON

imageset() {
    local path="$1" kind="$2" width="$3" height="$4" count="$5"
    local scale dims filename side
    mkdir -p "$path"
    {
        printf '{\n  %s,\n  "images": [\n' "$info"
        for ((scale=1; scale<=count; ++scale)); do
            dims="$((width*scale))x$((height*scale))"
            filename="$kind-${dims}.png"
            case "$kind" in
                Back)
                    magick -size "$dims" "xc:$ivory" -strip "PNG24:$path/$filename" ;;
                Front)
                    side=$((height*scale))
                    magick Brand.png -resize "${side}x${side}" -gravity center -background none \
                        -extent "$dims" -strip "PNG32:$path/$filename" ;;
                Shelf)
                    side=$((504*scale))
                    magick Brand.png -resize "${side}x${side}" -gravity center -background "$ivory" \
                        -extent "$dims" -strip "PNG24:$path/$filename" ;;
            esac
            if ((scale > 1)); then printf ',\n'; fi
            printf '    {"filename":"%s", "idiom":"tv", "scale":"%sx"}' "$filename" "$scale"
        done
        printf '\n  ]\n}\n'
    } > "$path/Contents.json"
}

stack() {
    local path="$brand/$1.imagestack" layer
    mkdir -p "$path"
    cat > "$path/Contents.json" <<JSON
{
  $info,
  "layers": [
    {"filename":"Front.imagestacklayer"},
    {"filename":"Back.imagestacklayer"}
  ]
}
JSON
    for layer in Front Back; do
        imageset "$path/$layer.imagestacklayer/Content.imageset" "$layer" "$2" "$3" "$4"
        printf '{%s}\n' "$info" > "$path/$layer.imagestacklayer/Contents.json"
    done
}

stack 'App Icon' 400 240 2
stack 'App Icon - App Store' 1280 768 1
imageset "$brand/Top Shelf Image.imageset" Shelf 1920 720 2
imageset "$brand/Top Shelf Image Wide.imageset" Shelf 2320 720 2
