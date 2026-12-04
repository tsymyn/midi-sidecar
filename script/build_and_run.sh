#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/MIDI Sidecar.app"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
build=(swift build -c release --build-system native --manifest-cache local --disable-sandbox)
"${build[@]}"
binary="$("${build[@]}" --show-bin-path)/MIDIRouter"
pkill -x MIDIRouter || true
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
iconset="$PWD/.build/Sidecar.iconset"
mkdir -p "$iconset"
swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" script/make_icon.swift "$iconset/icon_512x512@2x.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$iconset/icon_512x512@2x.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    if [[ "$size" != 512 ]]; then
        doubled=$((size * 2))
        sips -z "$doubled" "$doubled" "$iconset/icon_512x512@2x.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    fi
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/Sidecar.icns"
cp "$binary" "$app/Contents/MacOS/MIDIRouter"
cp LICENSE "$app/Contents/Resources/LICENSE"
version="$(cat VERSION)"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>MIDIRouter</string>
<key>CFBundleIdentifier</key><string>local.network-midi.router</string>
<key>CFBundleName</key><string>MIDI Sidecar</string>
<key>CFBundleIconFile</key><string>Sidecar.icns</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSLocalNetworkUsageDescription</key><string>Discover and connect to RTP-MIDI devices on your local network.</string>
<key>NSBonjourServices</key><array><string>_apple-midi._udp</string></array>
</dict></plist>
PLIST
open -n "$app"
if [[ "${1:-}" == --verify ]]; then
    sleep 1
    pgrep -x MIDIRouter
fi
