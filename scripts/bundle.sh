#!/bin/sh
# Builds dist/Starboard.app, signed with the local identity if present, else ad-hoc.
# Pass --install to also copy it to /Applications (needed for Launch at Login).
set -eu
cd "$(dirname "$0")/.."
swift build -c release
app=dist/Starboard.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/Starboard "$app/Contents/MacOS/Starboard"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.noaahh.starboard</string>
  <key>CFBundleName</key><string>Starboard</string>
  <key>CFBundleExecutable</key><string>Starboard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
# A stable identity (scripts/create-signing-cert.sh) keeps the Accessibility grant across rebuilds; ad-hoc doesn't.
identity="Starboard Local Signing"
security find-certificate -c "$identity" >/dev/null 2>&1 || identity=-
codesign --force --sign "$identity" "$app"
echo "built $app (signed with $identity)"
if [ "${1:-}" = "--install" ]; then
    rm -rf /Applications/Starboard.app
    cp -R "$app" /Applications/Starboard.app
    echo "installed /Applications/Starboard.app"
fi
