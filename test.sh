#!/bin/bash
# Builds and runs the offline engine tests (Apple toolchain only, no third-party code).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
TARGET="$(uname -m)-apple-macos15.0"
echo "== debug + AddressSanitizer"
swiftc -swift-version 5 -target "$TARGET" -Onone -g -sanitize=address \
  Sources/Core/*.swift Tests/main.swift -o .build/engine-tests-asan
.build/engine-tests-asan
echo "== optimized"
swiftc -swift-version 5 -target "$TARGET" -O \
  Sources/Core/*.swift Tests/main.swift -o .build/engine-tests
.build/engine-tests
