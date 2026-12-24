#!/bin/bash
# Build BuiltinDisplay.app + builtin-display CLI into ./build
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
OUT="$ROOT/build"
APP="$OUT/BuiltinDisplay.app"
RES="$APP/Contents/Resources"
BIN="$APP/Contents/MacOS"

rm -rf "$OUT"
mkdir -p "$BIN" "$RES"

# 1) App icon (.icns from icon_1024.png)
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for spec in "16 icon_16x16" "32 icon_16x16@2x" "32 icon_32x32" "64 icon_32x32@2x" \
            "128 icon_128x128" "256 icon_128x128@2x" "256 icon_256x256" \
            "512 icon_256x256@2x" "512 icon_512x512" "1024 icon_512x512@2x"; do
  set -- $spec
  sips -z "$1" "$1" "$ROOT/ui/icon_1024.png" --out "$ICONSET/$2.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"

# 2) Menu bar status icons
cp "$ROOT/ui/status_active.png" "$ROOT/ui/status_inactive.png" "$RES/"

# 3) Info.plist
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>BuiltinDisplay</string>
<key>CFBundleDisplayName</key><string>内置屏开关</string>
<key>CFBundleIdentifier</key><string>local.hermes.builtindisplay</string>
<key>CFBundleExecutable</key><string>BuiltinDisplay</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>1.1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF

# 4) Compile
swiftc -O -framework AppKit -framework CoreGraphics -framework IOKit \
  -o "$BIN/BuiltinDisplay" "$ROOT/ui/MenuBarApp.swift"
codesign --force --deep -s - "$APP" >/dev/null 2>&1 || true

# 5) CLI
swiftc -O -o "$OUT/builtin-display" "$ROOT/builtin-display.swift"

echo "Built:"
echo "  $APP"
echo "  $OUT/builtin-display"
