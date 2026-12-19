#!/bin/bash
# Builds a universal (Apple silicon + Intel) macscr.app, plus a zip and a dmg, into ./build.
# Needs Xcode or the Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

APP="build/macscr.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

for ARCH in arm64 x86_64; do
  xcrun -sdk macosx swiftc -O -swift-version 5 \
    -target "$ARCH-apple-macos14.0" \
    Sources/*.swift \
    -o "build/obj/macscr-$ARCH"
done
lipo -create build/obj/macscr-arm64 build/obj/macscr-x86_64 -output "$APP/Contents/MacOS/macscr"

cp Info.plist "$APP/Contents/Info.plist"
# Build number (used by the updater). CI sets it to the run number.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-0}" "$APP/Contents/Info.plist"

# SIGN_IDENTITY: a code-signing certificate name, or "-" for ad-hoc signing.
codesign --force --sign "${SIGN_IDENTITY:--}" --identifier com.tcord360.macscr "$APP"
codesign --verify --verbose "$APP"

# Zip of the .app
ditto -c -k --keepParent "$APP" build/macscr-app.zip

# Disk image with an Applications shortcut
mkdir -p build/dmg
cp -R "$APP" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -volname macscr -srcfolder build/dmg -ov -format UDZO build/macscr.dmg

echo "Built $APP, build/macscr-app.zip and build/macscr.dmg"
