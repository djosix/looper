#!/bin/bash
# Developer tools (Apple toolchain only).
#   ./tools.sh preview [out.png] [width] [height]   render the UI offscreen with fake state
#   ./tools.sh smoke                                  CoreAudio smoke test on real hardware
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
TARGET="$(uname -m)-apple-macos15.0"
case "${1:-}" in
  preview)
    APP_SOURCES=$(ls Sources/App/*.swift | grep -v LooperApp.swift)
    swiftc -swift-version 5 -target "$TARGET" -Onone Sources/Core/*.swift $APP_SOURCES \
      Tools/Preview/main.swift -o .build/preview
    .build/preview "${2:-.build/preview.png}" "${3:-1400}" "${4:-860}"
    ;;
  smoke)
    swiftc -swift-version 5 -target "$TARGET" -O Sources/Core/*.swift \
      Sources/App/AudioDevices.swift Sources/App/AudioIO.swift Tools/Smoke/main.swift -o .build/smoke
    .build/smoke
    ;;
  *)
    sed -n '2,4p' "$0"; exit 2 ;;
esac
