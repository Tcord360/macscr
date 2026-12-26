#!/bin/sh
# Build the old (2.21) and new version of the capture code with the test, and run both.
cd "$(dirname "$0")/.." || exit 1
mkdir -p build/smoke
for v in old new; do
  src=Sources; [ $v = old ] && src=smoke/old/Sources
  swiftc -O -swift-version 5 -target $(uname -m)-apple-macos14.0 $(ls $src/*.swift | grep -v /main.swift) smoke/main.swift -o build/smoke/$v || exit 1
done
sw_vers
for v in old new; do echo "STATE ===== $v version"; build/smoke/$v "$PWD/build/smoke" 2>&1 | grep STATE; sleep 3; done
