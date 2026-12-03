#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/cache
stage="$(mktemp -d "$PWD/build/test-stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Sources" "$stage/Tests"
sources=()
for source in Sources/*.swift; do
    if [[ "$source" != "Sources/main.swift" ]]; then
        cp "$source" "$stage/$source"
        sources+=("$stage/$source")
    fi
done
cp Tests/*.swift "$stage/Tests/"
export CLANG_MODULE_CACHE_PATH="$PWD/build/cache"
xcrun swiftc -D FRAMEBAR_TESTING -whole-module-optimization -swift-version 5 -target "$(uname -m)-apple-macos15" -module-cache-path "$PWD/build/cache" -o "$stage/FramebarTests" "${sources[@]}" "$stage"/Tests/*.swift
(cd "$stage" && shasum -a 256 Sources/*.swift Tests/*.swift) > "$stage/FramebarTests.inputs"
mv "$stage/FramebarTests" build/FramebarTests
mv "$stage/FramebarTests.inputs" build/FramebarTests.inputs
shasum -a 256 -c --quiet build/FramebarTests.inputs
build/FramebarTests "$@"
