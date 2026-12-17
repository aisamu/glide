#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/Glide.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

SWIFT="/Library/Developer/CommandLineTools/usr/bin/swift"
if [[ ! -x "$SWIFT" ]]; then
  SWIFT="$(command -v swift)"
fi

CXX_FLAGS=()
if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/c++/v1" ]]; then
  CXX_FLAGS=(-Xcxx -isystem -Xcxx /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/c++/v1)
fi

CC_FLAGS=(-Xcc -O3)
if [[ "$(uname -m)" == "arm64" ]]; then
  CC_FLAGS+=(-Xcc -mcpu=native)
fi

echo "Building Glide release binaries..."
cd "$ROOT_DIR"
"$SWIFT" build -c release "${CC_FLAGS[@]}" "${CXX_FLAGS[@]}"

BIN_DIR="$("$SWIFT" build -c release --show-bin-path)"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES/bin"

cp "$BIN_DIR/GlideApp" "$MACOS_DIR/GlideApp"
cp "$BIN_DIR/glide" "$RESOURCES/bin/glide"
cp -R "$BIN_DIR"/*.bundle "$RESOURCES/" 2>/dev/null || true
chmod +x "$MACOS_DIR/GlideApp" "$RESOURCES/bin/glide"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>GlideApp</string>
  <key>CFBundleIdentifier</key>
  <string>dev.glide.Glide</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Glide</string>
  <key>CFBundleDisplayName</key>
  <string>Glide</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Glide uses the microphone for local voice commands and live voice sessions.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Glide uses on-device speech recognition to turn your voice commands into text locally.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Glide uses Apple Events to automate apps and trigger Shortcuts and Raycast commands cleanly.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Glide captures the active display or window only when needed to read unlabeled text or locate visual controls.</string>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
  SIGN_ID="${GLIDE_SIGN_IDENTITY:--}"
  if [[ "$SIGN_ID" == "-" ]]; then
    echo "Ad-hoc signing Glide.app (set GLIDE_SIGN_IDENTITY to keep TCC permissions across rebuilds)..."
  else
    echo "Signing Glide.app with identity '$SIGN_ID'..."
  fi
  codesign --force --deep --sign "$SIGN_ID" --identifier "dev.glide.Glide" "$APP_DIR"
fi

echo "Built $APP_DIR"
