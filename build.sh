#!/bin/sh
# ./build.sh        run the tests, then build SpacesMemory.app into ./build and copy it to ~/Applications
# ./build.sh test   run the tests only
set -e
cd "$(dirname "$0")"
mkdir -p build

echo "Running tests…"
swiftc -swift-version 5 -parse-as-library Sources/Core.swift Tests/CoreTests.swift -o build/core-tests
build/core-tests
[ "$1" = "test" ] && exit 0

APP=build/SpacesMemory.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library Sources/Core.swift Sources/SpacesMemory.swift -o "$APP/Contents/MacOS/SpacesMemory"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.spaces-memory</string>
  <key>CFBundleName</key><string>Spaces Memory</string>
  <key>CFBundleExecutable</key><string>SpacesMemory</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/SpacesMemory.app"
cp -R "$APP" "$HOME/Applications/"
echo "Built $HOME/Applications/SpacesMemory.app"
