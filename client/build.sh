#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p client/build
out=$(mktemp -d "$PWD/client/build/release.XXXXXXXX")
app="$out/Basalt Realtime.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources"
cp client/Info.plist "$app/Contents/Info.plist"
cp LICENSE THIRD_PARTY_LICENSES "$resources"
cp -R client/Shaders "$resources"
icons="$out/AppIcon.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" client/AppIcon.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" client/AppIcon.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$resources/AppIcon.icns"
.venv/bin/python client/voice_cues.py "$resources/VoiceSounds"
.venv/bin/python -m PyInstaller --noconfirm --onedir --name peer \
    --log-level WARN --paths . --specpath "$out" --distpath "$resources" \
    --workpath "$out/work" --collect-submodules av client/bridge/entry.py
.venv/bin/python client/bridge/licenses.py "$resources"
minimum=$(plutil -extract LSMinimumSystemVersion raw -o - "$app/Contents/Info.plist")
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx${minimum}" \
    -parse-as-library -O client/Sources/*.swift -o "$app/Contents/MacOS/BasaltRealtime"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
