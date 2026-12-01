#!/bin/bash
# Builds Looper.app with the Apple toolchain only (no package manager, no third-party code).
set -euo pipefail
cd "$(dirname "$0")"
CONFIG="${1:-release}"
TARGET="$(uname -m)-apple-macos15.0"
APP=build/Looper.app
FLAGS=(-swift-version 5 -target "$TARGET" -parse-as-library)
if [ "$CONFIG" = "debug" ]; then FLAGS+=(-Onone -g); else FLAGS+=(-O -wmo); fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc "${FLAGS[@]}" \
  Sources/Core/*.swift Sources/App/*.swift \
  -framework SwiftUI -framework AppKit -framework CoreAudio -framework AudioToolbox \
  -framework CoreMIDI -framework AVFoundation \
  -o "$APP/Contents/MacOS/Looper"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"
