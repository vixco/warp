#!/bin/bash
# Builds the native macOS host engine (capture, encode, input, virtual displays).
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname)" != "Darwin" ]]; then
  echo "skip native engine (macOS only)"
  exit 0
fi

mkdir -p native/bin
ARCH="$(uname -m)"

echo "building warp-host ($ARCH)"
swiftc -O -swift-version 5 \
  -target "${ARCH}-apple-macos13.0" \
  -import-objc-header native/mac/engine/Private.h \
  native/mac/engine/*.swift \
  -o native/bin/warp-host

echo "native engine built -> native/bin"
