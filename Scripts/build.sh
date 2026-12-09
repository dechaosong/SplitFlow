#!/bin/zsh
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${APP_DIR:-$HOME/Applications/SplitFlow.app}"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos13.0"

mkdir -p "$(dirname "$APP_DIR")" "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

echo "Compiling SplitFlow & sysdns-relay for ${TARGET}..."
swiftc -O \
  -target "$TARGET" \
  -framework AppKit \
  -framework SwiftUI \
  -framework CFNetwork \
  "$REPO_DIR/Sources/SplitFlow/SplitFlow.swift" \
  -o "$APP_DIR/Contents/MacOS/SplitFlow"

swiftc -O \
  -target "$TARGET" \
  -framework SystemConfiguration \
  "$REPO_DIR/Sources/SysDnsRelay/sysdns-relay.swift" \
  -o "$APP_DIR/Contents/MacOS/sysdns-relay"

cp "$REPO_DIR/Assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$REPO_DIR/Assets/CatAvatar.png" "$APP_DIR/Contents/Resources/CatAvatar.png"

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>SplitFlow</string>
  <key>CFBundleExecutable</key>
  <string>SplitFlow</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>local.splitflow.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>SplitFlow</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.6.1</string>
  <key>CFBundleVersion</key>
  <string>10</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_DIR"
touch "$APP_DIR"

echo "Built: $APP_DIR"
if [[ "${LAUNCH_AFTER_BUILD:-1}" == "1" ]]; then
  pkill -x SplitFlow 2>/dev/null || true
  sleep 0.4
  open "$APP_DIR"
  echo "Launched SplitFlow.app"
fi
