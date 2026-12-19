#!/bin/sh
# ./build.sh        run the tests, then build SpacesMemory.app into ./build and copy it to ~/Applications
# ./build.sh test   run the tests only
# ./build.sh run    build, then quit the running copy and open the new one
#
# The app is signed with a local certificate, "SpacesMemory Local Signing",
# made on the first build and kept in a keychain of its own,
# ~/Library/Keychains/spaces-memory-signing.keychain-db (its password is just
# "spaces-memory": it holds nothing else). Because the certificate stays the
# same, macOS keeps the Accessibility permission across rebuilds. (Signed
# without it, every build counts as a new app.)
# To remove it: security delete-keychain ~/Library/Keychains/spaces-memory-signing.keychain-db
set -e
cd "$(dirname "$0")"
mkdir -p build

echo "Running tests…"
swiftc -swift-version 5 -parse-as-library Sources/Core.swift Tests/CoreTests.swift -o build/core-tests
build/core-tests
[ "$1" = "test" ] && exit 0

APP=build/SpacesMemory.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# The icon is drawn by Tools/make-icon.swift; redrawn only when that changes.
if [ ! -f build/AppIcon.icns ] || [ Tools/make-icon.swift -nt build/AppIcon.icns ]; then
  echo "Drawing the icon…"
  rm -rf build/AppIcon.iconset
  swift Tools/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
swiftc -O -swift-version 5 -parse-as-library Sources/Core.swift Sources/SpacesMemory.swift -o "$APP/Contents/MacOS/SpacesMemory"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.spaces-memory</string>
  <key>CFBundleName</key><string>Spaces Memory</string>
  <key>CFBundleExecutable</key><string>SpacesMemory</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST

IDENTITY="SpacesMemory Local Signing"
KEYCHAIN="$HOME/Library/Keychains/spaces-memory-signing.keychain-db"
KCPASS=spaces-memory
if [ ! -f "$KEYCHAIN" ]; then
  echo "Making the local signing certificate \"$IDENTITY\" (once)…"
  T=$(mktemp -d)
  cat > "$T/cert.cfg" <<CFG
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CFG
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$T/cert.cfg" \
    -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -out "$T/id.p12" -passout pass:local
  security create-keychain -p "$KCPASS" "$KEYCHAIN"
  security set-keychain-settings "$KEYCHAIN"   # don't lock itself
  security import "$T/id.p12" -k "$KEYCHAIN" -P local -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KCPASS" "$KEYCHAIN" >/dev/null
  rm -rf "$T"
fi
security unlock-keychain -p "$KCPASS" "$KEYCHAIN"
codesign --force --keychain "$KEYCHAIN" --sign "$IDENTITY" "$APP"
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/SpacesMemory.app"
cp -R "$APP" "$HOME/Applications/"
echo "Built $HOME/Applications/SpacesMemory.app"

if [ "$1" = "run" ]; then
  pkill -x SpacesMemory && sleep 1 || true
  open "$HOME/Applications/SpacesMemory.app"
  echo "Opened it; log: ~/Library/Logs/SpacesMemory.log"
fi
