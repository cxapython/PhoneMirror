#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/phone-icon.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/AppIcon.iconset"
for pt in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
        px=$((pt * scale))
        rsvg-convert --width "$px" --height "$px" "$root/Assets/AppIcon.svg" \
            --output "$work/AppIcon.iconset/icon_${pt}x${pt}${suffix}.png"
    done
done
/usr/bin/iconutil -c icns "$work/AppIcon.iconset" -o "$root/Assets/AppIcon.icns"
