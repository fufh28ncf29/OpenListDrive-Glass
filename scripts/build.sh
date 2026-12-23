#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="OpenListDrive"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
VERSION="1.0.0"
ARCH="$(uname -m)"
DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-${ARCH}.dmg"

# Zero Apple Developer-signing dependency: defaults to ad-hoc ("-").
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
APP_ENTITLEMENTS="$ROOT_DIR/Entitlements/OpenListDrive.entitlements"

echo "==> [1/6] Building OpenListDrive (Release, zero FileProvider/signing dependencies)..."
cd "$ROOT_DIR"
swift build -c release --disable-sandbox

BIN_DIR="$(swift build -c release --disable-sandbox --show-bin-path)"
MAIN_BIN="$BIN_DIR/OpenListDrive"

if [[ ! -x "$MAIN_BIN" ]]; then
  echo "ERROR: Compiled binary not found at $MAIN_BIN" >&2
  exit 1
fi

echo "==> [2/6] Verifying native binary has zero WebKit dependency..."
if otool -L "$MAIN_BIN" | grep -q WebKit; then
  echo "ERROR: Unexpected WebKit linkage detected!" >&2
  exit 1
fi

if [[ ! -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  swift "$ROOT_DIR/scripts/generate_icon.swift" "$ROOT_DIR/Resources/AppIcon.icns"
fi

echo "==> [3/6] Assembling ${APP_NAME}.app..."
rm -rf "$APP_BUNDLE" "$DMG_PATH"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources/Binaries"

cp "$MAIN_BIN" "$APP_BUNDLE/Contents/MacOS/OpenListDrive"
chmod +x "$APP_BUNDLE/Contents/MacOS/OpenListDrive"
cp "$ROOT_DIR/Resources/Info-App.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
[[ -f "$ROOT_DIR/LICENSE" ]] && cp "$ROOT_DIR/LICENSE" "$APP_BUNDLE/Contents/Resources/LICENSE"
[[ -f "$ROOT_DIR/THIRD_PARTY_NOTICES.md" ]] && cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$APP_BUNDLE/Contents/Resources/THIRD_PARTY_NOTICES.md"
printf "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> [4/6] Embedding official OpenList Go Core & rclone binaries..."
OPENLIST_SRC="$ROOT_DIR/Vendor/openlist/openlist"
if [[ -x "$OPENLIST_SRC" ]]; then
  cp "$OPENLIST_SRC" "$APP_BUNDLE/Contents/Resources/Binaries/openlist"
  chmod +x "$APP_BUNDLE/Contents/Resources/Binaries/openlist"
  echo "    Embedded: $("$OPENLIST_SRC" version | grep '^Version:' || true)"
else
  echo "WARNING: Vendor/openlist/openlist not found; building without bundled OpenList core." >&2
fi

RCLONE_SRC="$ROOT_DIR/Vendor/rclone/rclone"
if [[ -x "$RCLONE_SRC" ]]; then
  cp "$RCLONE_SRC" "$APP_BUNDLE/Contents/Resources/Binaries/rclone"
  chmod +x "$APP_BUNDLE/Contents/Resources/Binaries/rclone"
  echo "    Embedded: $("$RCLONE_SRC" version | sed -n '1p' || true)"
else
  echo "WARNING: Vendor/rclone/rclone not found; building without bundled rclone." >&2
fi

python3 "$ROOT_DIR/scripts/package-cinema.py" "$APP_BUNDLE/Contents/Resources" "$ARCH"

echo "==> [5/6] Signing bundle (identity: ${SIGN_IDENTITY})..."
SIGN_OPTS=(--force --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  SIGN_OPTS+=(--options runtime --timestamp)
fi

if [[ -x "$APP_BUNDLE/Contents/Resources/Binaries/openlist" ]]; then
  codesign "${SIGN_OPTS[@]}" "$APP_BUNDLE/Contents/Resources/Binaries/openlist"
fi
if [[ -x "$APP_BUNDLE/Contents/Resources/Binaries/rclone" ]]; then
  codesign "${SIGN_OPTS[@]}" "$APP_BUNDLE/Contents/Resources/Binaries/rclone"
fi

codesign "${SIGN_OPTS[@]}" --entitlements "$APP_ENTITLEMENTS" "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

if [[ "${SKIP_DMG:-0}" == "1" ]]; then
  echo "==> [6/6] Skipping DMG creation (SKIP_DMG=1)."
  exit 0
fi

echo "==> [6/6] Packaging DMG installer at $DMG_PATH..."
DMG_STAGING="$(mktemp -d)"
trap 'rm -rf "$DMG_STAGING"' EXIT
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"

hdiutil create \
  -volname "OpenList Drive" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

echo ""
echo "BUILD SUCCEEDED!"
echo "  App Bundle : $APP_BUNDLE"
echo "  DMG Output : $DMG_PATH"
ls -lh "$DMG_PATH"
