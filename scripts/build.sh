#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="OpenListDrive"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
VERSION="1.0.0"
HOST_ARCH="$(uname -m)"
ARCH="${TARGET_ARCH:-arm64}"
DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-${ARCH}.dmg"

# Zero Apple Developer-signing dependency: defaults to ad-hoc ("-").
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
APP_ENTITLEMENTS="$ROOT_DIR/Entitlements/OpenListDrive.entitlements"

echo "==> [1/6] Building OpenListDrive (Release, arch=${ARCH}, host=${HOST_ARCH})..."
cd "$ROOT_DIR"
SWIFT_BUILD_ARGS=(-c release --disable-sandbox)
if [[ "$HOST_ARCH" != "$ARCH" ]]; then
  SWIFT_BUILD_ARGS+=(--arch "$ARCH")
fi
swift build "${SWIFT_BUILD_ARGS[@]}"

BIN_DIR="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)"
MAIN_BIN="$BIN_DIR/OpenListDrive"

if [[ ! -x "$MAIN_BIN" ]]; then
  echo "ERROR: Compiled binary not found at $MAIN_BIN" >&2
  exit 1
fi

echo "==> [2/6] Verifying native macOS binary (modular WebKit allowed for BookReader & qBittorrent)..."
otool -L "$MAIN_BIN" | head -n 20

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
if [[ -d "$ROOT_DIR/shared/book-reader" ]]; then
  rm -rf "$APP_BUNDLE/Contents/Resources/BookReader"
  cp -R "$ROOT_DIR/shared/book-reader" "$APP_BUNDLE/Contents/Resources/BookReader"
fi
[[ -f "$ROOT_DIR/LICENSE" ]] && cp "$ROOT_DIR/LICENSE" "$APP_BUNDLE/Contents/Resources/LICENSE"
[[ -f "$ROOT_DIR/THIRD_PARTY_NOTICES.md" ]] && cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$APP_BUNDLE/Contents/Resources/THIRD_PARTY_NOTICES.md"
printf "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> [4/6] Embedding official OpenList Go Core & rclone binaries..."
OPENLIST_SRC="$ROOT_DIR/Vendor/openlist/openlist"
if [[ -x "$OPENLIST_SRC" ]]; then
  cp "$OPENLIST_SRC" "$APP_BUNDLE/Contents/Resources/Binaries/openlist"
  chmod +x "$APP_BUNDLE/Contents/Resources/Binaries/openlist"
  if [[ "$HOST_ARCH" == "$ARCH" ]]; then
    echo "    Embedded: $("$OPENLIST_SRC" version | grep '^Version:' || true)"
  else
    echo "    Embedded arm64 openlist binary (cross-built on ${HOST_ARCH})"
  fi
else
  echo "WARNING: Vendor/openlist/openlist not found; building without bundled OpenList core." >&2
fi

RCLONE_SRC="$ROOT_DIR/Vendor/rclone/rclone"
if [[ -x "$RCLONE_SRC" ]]; then
  cp "$RCLONE_SRC" "$APP_BUNDLE/Contents/Resources/Binaries/rclone"
  chmod +x "$APP_BUNDLE/Contents/Resources/Binaries/rclone"
  if [[ "$HOST_ARCH" == "$ARCH" ]]; then
    echo "    Embedded: $("$RCLONE_SRC" version | sed -n '1p' || true)"
  else
    echo "    Embedded arm64 rclone binary (cross-built on ${HOST_ARCH})"
  fi
else
  echo "WARNING: Vendor/rclone/rclone not found; building without bundled rclone." >&2
fi

GLASS_ENGINE_SRC="$ROOT_DIR/Vendor/glass-engine/glass-engine"
if [[ ! -x "$GLASS_ENGINE_SRC" && -d "$ROOT_DIR/engine-go" ]] && command -v go >/dev/null 2>&1; then
  echo "    Building unified Go Glass Engine (darwin/${ARCH})..."
  mkdir -p "$ROOT_DIR/Vendor/glass-engine"
  (cd "$ROOT_DIR/engine-go" && CGO_ENABLED=0 GOOS=darwin GOARCH="$ARCH" go build -trimpath -ldflags="-s -w" -o "$GLASS_ENGINE_SRC" ./cmd/glass-engine)
fi
if [[ -x "$GLASS_ENGINE_SRC" ]]; then
  cp "$GLASS_ENGINE_SRC" "$APP_BUNDLE/Contents/Resources/Binaries/glass-engine"
  chmod +x "$APP_BUNDLE/Contents/Resources/Binaries/glass-engine"
  echo "    Embedded unified Go backend: Binaries/glass-engine"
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
if [[ -x "$APP_BUNDLE/Contents/Resources/Binaries/glass-engine" ]]; then
  codesign "${SIGN_OPTS[@]}" "$APP_BUNDLE/Contents/Resources/Binaries/glass-engine"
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

DMG_CREATED=0
for attempt in 1 2 3 4 5; do
  rm -f "$DMG_PATH"
  if hdiutil create \
    -volname "OpenList Drive" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH"; then
    DMG_CREATED=1
    break
  fi
  echo "hdiutil create attempt $attempt failed (likely runner Spotlight lock); retrying in 8s..."
  sleep 8
done
if [[ "$DMG_CREATED" != "1" ]]; then
  echo "ERROR: hdiutil create failed after 5 attempts." >&2
  exit 1
fi

echo ""
echo "BUILD SUCCEEDED!"
echo "  App Bundle : $APP_BUNDLE"
echo "  DMG Output : $DMG_PATH"
ls -lh "$DMG_PATH"
