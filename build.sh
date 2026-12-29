#!/bin/bash
# Builds build/Gmail.app. Usage: ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Gmail.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

# Universal binary (Apple silicon and Intel), runs on macOS 13 and later.
for arch in arm64 x86_64; do
    xcrun swiftc -O -swift-version 5 -target "$arch-apple-macos13.0" \
        -framework AppKit -framework WebKit \
        -o "build/Gmail-$arch" Sources/main.swift
done
lipo -create build/Gmail-arm64 build/Gmail-x86_64 -output "$APP/Contents/MacOS/Gmail"
rm build/Gmail-arm64 build/Gmail-x86_64

cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "Built $APP"
