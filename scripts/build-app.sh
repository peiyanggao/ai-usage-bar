#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/AI Usage Bar.app"
SDK_ARGS=()
SANDBOX_ARGS=()

# Sign with a stable identity so the Keychain ACL survives rebuilds (avoids the
# repeated login-password prompts you get with ad-hoc signing, whose fingerprint
# changes every build). Override with CODESIGN_IDENTITY; falls back to ad-hoc
# ("-") if the named identity isn't in the keychain.
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-Codex Usage Bar Local Code Signing}"
if [[ "$CODESIGN_IDENTITY" != "-" ]] && ! security find-identity -v -p codesigning 2>/dev/null | grep -qF "$CODESIGN_IDENTITY"; then
  echo "warning: signing identity '$CODESIGN_IDENTITY' not found; using ad-hoc" >&2
  CODESIGN_IDENTITY="-"
fi

# Some Command Line Tools installs ship a newer default SDK than their Swift
# compiler can read; fall back to a stable SDK if no full Xcode is present.
if [[ ! -d /Applications/Xcode.app ]]; then
  for sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk; do
    [[ -d "$sdk" ]] && SDK_ARGS=(--sdk "$sdk")
  done
fi
if [[ "${AI_USAGE_DISABLE_SWIFTPM_SANDBOX:-0}" == "1" ]]; then
  SANDBOX_ARGS=(--disable-sandbox)
fi

cd "$ROOT"
BUILD_ARGS=(-c release "${SDK_ARGS[@]}" "${SANDBOX_ARGS[@]}")
swift build "${BUILD_ARGS[@]}"
NATIVE="$ROOT/.build/release/AIUsageBar"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Build the second slice separately so development builds keep their native
# SwiftPM cache. Older Intel Touch Bar Macs can use the same release archive.
EXECUTABLE="$NATIVE"
if [[ "${AI_USAGE_UNIVERSAL:-0}" == "1" ]]; then
  case "$(lipo -archs "$NATIVE")" in
    arm64) OTHER=x86_64 ;;
    x86_64) OTHER=arm64 ;;
    *) echo "Unexpected host architecture" >&2; exit 1 ;;
  esac
  OTHER_ARGS=("${BUILD_ARGS[@]}" --scratch-path "$WORK/other" --triple "$OTHER-apple-macosx13.0")
  swift build "${OTHER_ARGS[@]}"
  OTHER_BIN="$(swift build "${OTHER_ARGS[@]}" --show-bin-path)/AIUsageBar"
  EXECUTABLE="$WORK/AIUsageBar"
  lipo -create "$NATIVE" "$OTHER_BIN" -output "$EXECUTABLE"
  lipo "$EXECUTABLE" -verify_arch arm64 x86_64
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$EXECUTABLE" "$APP/Contents/MacOS/AIUsageBar"
cp "$ROOT/App/Info.plist" "$APP/Contents/Info.plist"
ditto "$ROOT/browser-extension" "$APP/Contents/Resources/Gemini Chrome Extension"

# Build the app icon (.icns) from the binary's icon renderer, cached under build/.
ICNS="$ROOT/build/AppIcon.icns"
if [[ ! -f "$ICNS" || "$NATIVE" -nt "$ICNS" ]]; then
  ICONSET="$WORK/AppIcon.iconset"
  mkdir -p "$ICONSET"
  BASE="$WORK/icon_1024.png"
  AI_USAGE_ICON="$BASE" "$NATIVE"
  for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz"          "$BASE" --out "$ICONSET/icon_${sz}x${sz}.png"    >/dev/null
    sips -z $((sz*2)) $((sz*2))  "$BASE" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$ICNS"
fi
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP"

echo "$APP"
