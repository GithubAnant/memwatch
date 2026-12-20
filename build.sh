#!/bin/bash
# Builds Memwatch.app without touching the installed copy.
set -euo pipefail
cd "$(dirname "$0")"
APP=build/native/Memwatch.app

export MACOSX_DEPLOYMENT_TARGET=13.0
cargo build --locked --release
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/icon.iconset
swiftc -target "$(uname -m)-apple-macos13.0" -O -import-objc-header bridge.h Memwatch.swift target/release/libmemwatch.a -o "$APP/Contents/MacOS/Memwatch"
cp Info.plist "$APP/Contents/"
sed "s|__NODE__|$(base64 < nodejsHex.svg | tr -d '\n')|" Dashboard.html > "$APP/Contents/Resources/Dashboard.html"

swift make_icon.swift build/icon.png "$APP/Contents/Resources/menubar.png"
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out "build/icon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) build/icon.png --out "build/icon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns build/icon.iconset -o "$APP/Contents/Resources/Memwatch.icns"

codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
if nm -u "$APP/Contents/MacOS/Memwatch" | grep '_sqlite3_' ; then
  echo "Unexpected system SQLite dependency" >&2
  exit 1
fi
"$APP/Contents/MacOS/Memwatch" --benchmark >/dev/null
echo "$PWD/$APP"
