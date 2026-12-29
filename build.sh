#!/bin/bash
# Builds build/Gmail.app. Usage: ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Gmail.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

xcrun swiftc -O -swift-version 5 \
    -framework AppKit -framework WebKit \
    -o "$APP/Contents/MacOS/Gmail" Sources/main.swift

cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "Built $APP"
