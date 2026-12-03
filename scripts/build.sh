#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/cache build/icon.iconset
export CLANG_MODULE_CACHE_PATH="$PWD/build/cache"
export SWIFT_MODULECACHE_PATH="$PWD/build/cache"
arch="$(uname -m)"
app="$PWD/build/Framebar.app"
stage="$(mktemp -d "$PWD/build/stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
contents="$stage/Framebar.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
mkdir -p "$stage/Sources" "$stage/Resources"
cp Sources/*.swift "$stage/Sources/"
cp Resources/Info.plist Resources/Framebar.entitlements "$stage/Resources/"
if [[ ! -f build/Framebar.icns || scripts/icon.swift -nt build/Framebar.icns ]]; then
    xcrun swift -module-cache-path "$PWD/build/cache" scripts/icon.swift "$PWD/build/icon.iconset"
    iconutil -c icns build/icon.iconset -o build/Framebar.icns
fi
cp build/Framebar.icns "$contents/Resources/"
cp "$stage/Resources/Info.plist" "$contents/"
xcrun swiftc -swift-version 5 -target "$arch-apple-macos15" -O -whole-module-optimization -module-cache-path "$PWD/build/cache" -o "$contents/MacOS/Framebar" "$stage"/Sources/*.swift
(cd "$stage" && shasum -a 256 Sources/*.swift Resources/Info.plist Resources/Framebar.entitlements) > "$contents/Resources/source-manifest.txt"
# A per-checkout signing identity lets macOS recognize updates to a local install.
# Source downloads and other checkouts use ad-hoc signing by default.
identity="$(git config --local --get framebar.signingIdentity 2>/dev/null || true)"
codesign --force --sign "${identity:--}" --options runtime --entitlements "$stage/Resources/Framebar.entitlements" "$stage/Framebar.app"
codesign --verify --strict "$stage/Framebar.app"
if [[ -e "$app" ]]; then mv "$app" "$stage/previous.app"; fi
if ! mv "$stage/Framebar.app" "$app"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi
    exit 1
fi
echo "Built $app"
