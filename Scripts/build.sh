#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

build="$PWD/.build"
stage="$(mktemp -d "$build.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Android Files.app"
iconset="$stage/AppIcon.iconset"
mkdir -p "$build/modules" "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset"
cp Resources/Info.plist "$app/Contents/Info.plist"

for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    pixels=$((size * 2))
    sips -z "$pixels" "$pixels" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
xcrun swiftc -module-cache-path "$build/modules" Scripts/MakeIcon.swift -o "$stage/make-icon"
"$stage/make-icon" "$iconset" "$app/Contents/Resources/AppIcon.icns"

for arch in arm64 x86_64; do
    xcrun swiftc -O -target "$arch-apple-macosx14.0" -module-cache-path "$build/modules" \
        Sources/*.swift -o "$stage/AndroidFiles-$arch"
done
lipo -create "$stage/AndroidFiles-arm64" "$stage/AndroidFiles-x86_64" -output "$app/Contents/MacOS/AndroidFiles"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
rm -rf "$build/Android Files.app"
mv "$app" "$build/"
printf '%s\n' "$build/Android Files.app"
