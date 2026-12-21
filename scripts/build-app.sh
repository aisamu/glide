#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/Glide.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
ENTITLEMENTS="$ROOT_DIR/scripts/Glide.entitlements"

PACKAGE="${GLIDE_PACKAGE:-0}"
for arg in "$@"; do
  case "$arg" in
    --package) PACKAGE=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

# Prefer DEVELOPER_DIR / Xcode swift when explicitly selected (e.g. Swift 6.2 in CI),
# otherwise fall back to Command Line Tools or PATH.
if [[ -n "${DEVELOPER_DIR:-}" && -x "$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift" ]]; then
  SWIFT="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
elif [[ -n "${DEVELOPER_DIR:-}" && -x "$DEVELOPER_DIR/usr/bin/swift" ]]; then
  SWIFT="$DEVELOPER_DIR/usr/bin/swift"
elif [[ -x "/Library/Developer/CommandLineTools/usr/bin/swift" ]]; then
  SWIFT="/Library/Developer/CommandLineTools/usr/bin/swift"
else
  SWIFT="$(command -v swift)"
fi

cd "$ROOT_DIR"

VERSION="${GLIDE_VERSION:-}"
if [[ -z "$VERSION" ]]; then
  TAG="$(git describe --tags --exact-match 2>/dev/null || true)"
  if [[ -n "$TAG" ]]; then
    VERSION="${TAG#v}"
  else
    VERSION="0.1.0"
  fi
fi
VERSION="${VERSION#v}"
BUILD_NUMBER="${GLIDE_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
BUNDLE_ID="${GLIDE_BUNDLE_ID:-dev.glide.Glide}"
ARCH="$(uname -m)"

CXX_FLAGS=()
if [[ -z "${DEVELOPER_DIR:-}" || "$DEVELOPER_DIR" == "/Library/Developer/CommandLineTools" ]]; then
  if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/c++/v1" ]]; then
    CXX_FLAGS=(-Xcxx -isystem -Xcxx /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/c++/v1)
  fi
fi

# Portable Apple Silicon baseline (apple-m1) for distributed builds so newer build hosts
# do not emit instructions that SIGILL on M1. Opt in locally with GLIDE_NATIVE_CPU=1.
# Also remap build root paths so host workspace directories are never embedded in release binaries.
SCRATCH_PATH="${GLIDE_SCRATCH_PATH:-$ROOT_DIR/.build}"
CC_FLAGS=(-Xcc -O3 -Xcc "-ffile-prefix-map=${ROOT_DIR}=." -Xcxx "-ffile-prefix-map=${ROOT_DIR}=.")
SWIFTC_FLAGS=(-Xswiftc -file-prefix-map -Xswiftc "${ROOT_DIR}=.")
if [[ "$ARCH" == "arm64" ]]; then
  if [[ "${GLIDE_NATIVE_CPU:-0}" == "1" ]]; then
    CC_FLAGS+=(-Xcc -mcpu=native)
  else
    CC_FLAGS+=(-Xcc -mcpu=apple-m1)
  fi
fi

echo "Building Glide $VERSION ($BUILD_NUMBER) for $ARCH using $SWIFT..."
"$SWIFT" build -c release --scratch-path "$SCRATCH_PATH" --product GlideApp "${CC_FLAGS[@]}" "${SWIFTC_FLAGS[@]}" ${CXX_FLAGS[@]+"${CXX_FLAGS[@]}"}
"$SWIFT" build -c release --scratch-path "$SCRATCH_PATH" --product glide "${CC_FLAGS[@]}" "${SWIFTC_FLAGS[@]}" ${CXX_FLAGS[@]+"${CXX_FLAGS[@]}"}

BIN_DIR="$("$SWIFT" build -c release --scratch-path "$SCRATCH_PATH" --show-bin-path)"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES/bin"

cp "$BIN_DIR/GlideApp" "$MACOS_DIR/GlideApp"
cp "$BIN_DIR/glide" "$RESOURCES/bin/glide"
if command -v strip >/dev/null 2>&1; then
  strip -x "$MACOS_DIR/GlideApp" "$RESOURCES/bin/glide" || true
fi
for bundle in "$BIN_DIR"/*.bundle; do
  [[ -e "$bundle" ]] && cp -R "$bundle" "$RESOURCES/"
done
chmod +x "$MACOS_DIR/GlideApp" "$RESOURCES/bin/glide"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>GlideApp</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Glide</string>
  <key>CFBundleDisplayName</key>
  <string>Glide</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Glide uses the microphone for local voice commands and live voice sessions.</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>Glide uses optional system-audio loopback only when Neural Echo Cancellation is enabled to cancel laptop speaker playback locally.</string>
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
  SIGN_OPTS=(--force --sign "$SIGN_ID")
  APP_SIGN_OPTS=()
  if [[ "$SIGN_ID" == "-" ]]; then
    echo "Ad-hoc signing Glide.app (set GLIDE_SIGN_IDENTITY to keep TCC permissions across upgrades)..."
  else
    echo "Signing Glide.app inside-out with hardened runtime using '$SIGN_ID'..."
    SIGN_OPTS+=(--options runtime --timestamp)
    if [[ -f "$ENTITLEMENTS" ]]; then
      APP_SIGN_OPTS+=(--entitlements "$ENTITLEMENTS")
    fi
  fi

  # Sign nested code inside-out (avoid deprecated --deep, which breaks notarization).
  # Skip resource-only SwiftPM .bundle folders that lack an Info.plist (sealed by the outer app's CodeResources).
  while IFS= read -r -d '' item; do
    if [[ "$item" == *.bundle && ! -f "$item/Info.plist" && ! -f "$item/Contents/Info.plist" ]]; then
      continue
    fi
    codesign "${SIGN_OPTS[@]}" "$item"
  done < <(find "$CONTENTS" \( -name "*.dylib" -o -name "*.framework" -o -name "*.bundle" \) -print0 2>/dev/null)

  codesign "${SIGN_OPTS[@]}" --identifier "${BUNDLE_ID}.cli" "$RESOURCES/bin/glide"
  codesign "${SIGN_OPTS[@]}" ${APP_SIGN_OPTS[@]+"${APP_SIGN_OPTS[@]}"} --identifier "$BUNDLE_ID" "$MACOS_DIR/GlideApp"
  codesign "${SIGN_OPTS[@]}" ${APP_SIGN_OPTS[@]+"${APP_SIGN_OPTS[@]}"} --identifier "$BUNDLE_ID" "$APP_DIR"
  codesign --verify --deep --strict "$APP_DIR"
fi

echo "Built $APP_DIR"

if [[ "$PACKAGE" == "1" ]]; then
  ZIP_NAME="Glide-${VERSION}-macos-${ARCH}.zip"
  ZIP_PATH="$DIST_DIR/$ZIP_NAME"
  rm -f "$ZIP_PATH" "$DIST_DIR/SHA256SUMS"
  ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"
  (cd "$DIST_DIR" && shasum -a 256 "$ZIP_NAME" > SHA256SUMS)
  echo "Packaged $ZIP_PATH"
  cat "$DIST_DIR/SHA256SUMS"
fi
