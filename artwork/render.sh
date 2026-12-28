#!/usr/bin/env bash
# Regenerate the checked-in AppIcon set. Development tools only: Inkscape 1.4
# and ImageMagick 7. No artwork tools are needed to build or install Keyline.
set -euo pipefail
cd "$(dirname "$0")"
assets=../Configuration/Assets.xcassets/AppIcon.appiconset
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export INKSCAPE_PROFILE_DIR="$work/profile" OMP_NUM_THREADS=2

# Supersample the vector layers, then use the same optical size for equal pixel grids.
for style in mac ios dark tinted; do
    sed "s/href=\"#mac\"/href=\"#$style\"/" Keyline.svg > "$work/$style.svg"
    inkscape "$work/$style.svg" --export-width=2048 --export-filename="$work/$style.png"
done
render() {
    local src=$1 side=$2 name=$3
    shift 3
    magick "$work/$src.png" -filter Lanczos -resize "${side}x${side}" "$@" \
        -strip -depth 8 -define png:exclude-chunks=date,time "$assets/Keyline-$name.png"
}
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        render mac "$((size * scale))" "$size@${scale}x" -define png:color-type=6
    done
done

# iOS masks all four edges. Dark artwork uses the system-supplied backdrop.
render ios 1024 iOS -alpha off -define png:color-type=2
render dark 1024 iOS-dark -define png:color-type=6
render tinted 1024 iOS-tinted -alpha off -colorspace Gray -define png:color-type=0
