#!/bin/bash
# Builds Adderall.app into the given directory (default: build/).
set -euo pipefail
cd "$(dirname "$0")"

app="${1:-build}/Adderall.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

swiftc -O -parse-as-library -target "$(uname -m)-apple-macos13.0" \
    Adderall.swift -o "$app/Contents/MacOS/Adderall"

cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.github.adderall</string>
    <key>CFBundleExecutable</key><string>Adderall</string>
    <key>CFBundleName</key><string>Adderall</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

"$app/Contents/MacOS/Adderall" --self-test
codesign --force -s - "$app"
echo "Built $app"
