#!/bin/bash
set -euo pipefail
work=$(mktemp -d target/.icon.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Steno.iconset"
/usr/bin/swiftc -module-cache-path target/modules mac/Lettermark.swift tools/AppIcon.swift -o "$work/draw"
"$work/draw" "$work/Steno.iconset"
/usr/bin/iconutil -c icns "$work/Steno.iconset" -o "$1/Steno.icns"
