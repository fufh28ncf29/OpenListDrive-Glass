#!/bin/bash
set -euo pipefail
# Prefer the latest installed stable 27.x SDK for iPhone Duo window resizing.
for xcode in /Applications/Xcode_27*.app; do
  if [[ -d "$xcode" && "$xcode" != *beta* ]]; then export DEVELOPER_DIR="$xcode/Contents/Developer"; fi
done
xcodebuild -version
swiftc -enable-bare-slash-regex mobile/ios/Library.swift mobile/tests/LibraryTest.swift -o /tmp/drive-tests
/tmp/drive-tests
swiftc -enable-bare-slash-regex mobile/ios/Library.swift mobile/ios/Storage.swift mobile/tests/AlbumTest.swift -o /tmp/album-tests
/tmp/album-tests
swiftc -enable-bare-slash-regex mobile/ios/Library.swift mobile/ios/GlassEngineClient.swift mobile/tests/UnifiedShellBridgeTest.swift -o /tmp/unified-bridge-tests
/tmp/unified-bridge-tests
mkdir -p out Payload/OpenListDrive.app
app=Payload/OpenListDrive.app
cp mobile/ios/Info.plist "$app/"
test -f vlc/MobileVLCKit.framework/MobileVLCKit || bash mobile/ios/vlc.sh
cp mobile/LICENSE core/versions.txt mobile/PLAYBACK.txt vlc/COPYING-VLC.txt "$app/"
if [[ -d shared/book-reader ]]; then
  rm -rf "$app/BookReader"
  cp -R shared/book-reader "$app/BookReader"
fi
vlcSrc=vlc/MobileVLCKit.framework
vlcDest="$app/Frameworks/MobileVLCKit.framework"
mkdir -p "$vlcDest"
cp "$vlcSrc/Info.plist" "$vlcDest/"
if [[ -f "$vlcSrc/PrivacyInfo.xcprivacy" ]]; then cp "$vlcSrc/PrivacyInfo.xcprivacy" "$vlcDest/"; fi
xcrun lipo "$vlcSrc/MobileVLCKit" -thin arm64 -output "$vlcDest/MobileVLCKit"
chmod +x "$vlcDest/MobileVLCKit"
if codesign -dv "$vlcDest/MobileVLCKit" 2>/dev/null; then codesign --remove-signature "$vlcDest/MobileVLCKit"; fi
# LiveContainer loads the guest as a dylib. Resolve relative to the guest image.
vlcFlags=(-Xlinker -rpath -Xlinker @loader_path/Frameworks -F "$PWD/vlc" -framework MobileVLCKit -framework QuartzCore -framework CoreText -framework CFNetwork -framework AudioToolbox -framework OpenGLES -framework CoreGraphics -framework VideoToolbox -framework CoreMedia -lxml2 -lbz2 -liconv -Xlinker -ObjC)
plutil -replace CFBundleVersion -string "${GITHUB_RUN_NUMBER:-1}" "$app/Info.plist"
plutil -lint "$app/Info.plist"
if [[ ! -f Resources/AppIcon.icns ]]; then
  swift scripts/generate_icon.swift Resources/AppIcon.icns
fi
for icon in 120:60x60@2x 180:60x60@3x 152:76x76@2x; do
  sips -s format png -z "${icon%:*}" "${icon%:*}" Resources/AppIcon.icns --out "$app/AppIcon${icon#*:}.png"
done
fw=$(find core -type d -name '*.framework' | grep '/ios-arm64/' | head -1)
test -n "$fw"
kmpFlags=()
kmpDir="shared-core/build/XCFrameworks/release/OpenListSharedCore.xcframework/ios-arm64"
if [[ -d "$kmpDir/OpenListSharedCore.framework" ]]; then
  echo "Linking static KMP OpenListSharedCore.framework from $kmpDir"
  kmpFlags=(-F "$PWD/$kmpDir" -framework OpenListSharedCore)
fi
xcrun --sdk iphoneos swiftc -target arm64-apple-ios17.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -swift-version 5 -enable-bare-slash-regex -Osize -whole-module-optimization \
  -F "$(dirname "$fw")" -framework Openlistlib ${kmpFlags[@]+"${kmpFlags[@]}"} -framework Security -framework SystemConfiguration \
  -framework CoreFoundation -framework UIKit -framework MobileCoreServices -framework QuickLook \
  -framework AVFoundation -framework AVKit -framework MediaPlayer -framework ImageIO -framework WebKit -framework CryptoKit \
  -lsqlite3 -lresolv -lz -lc++ \
  -Xlinker -no_adhoc_codesign "${vlcFlags[@]}" mobile/ios/*.swift mobile/ios/Core/Engine.swift -o "$app/OpenListDrive"
xcrun lipo "$app/OpenListDrive" -verify_arch arm64
otool -L "$app/OpenListDrive"
if otool -L "$app/OpenListDrive" | grep -E 'Openlistlib.framework|@rpath/[^ ]+\.framework' | grep -vF '@rpath/MobileVLCKit.framework/MobileVLCKit'; then exit 1; fi
if codesign -dv "$app/OpenListDrive" 2>/dev/null; then codesign --remove-signature "$app/OpenListDrive"; fi
zip -qry out/OpenListDrive-unsigned.ipa Payload
python3 mobile/tests/ipa.py out/OpenListDrive-unsigned.ipa
# Exercise a changed bundle ID and a new local signature in a disposable copy.
# Do not put this signature or any certificate into the distributable archive.
check_dir=$(mktemp -d)
ditto "$app" "$check_dir/Drive.app"
plutil -replace CFBundleIdentifier -string "test.resign.drive" "$check_dir/Drive.app/Info.plist"
codesign --force --sign - --timestamp=none "$check_dir/Drive.app/Frameworks/MobileVLCKit.framework"
codesign --force --sign - --timestamp=none "$check_dir/Drive.app"
codesign --verify --verbose=2 "$check_dir/Drive.app"
codesign -dvv "$check_dir/Drive.app" 2>&1 | grep -Fx 'Identifier=test.resign.drive'

(cd out && shasum -a 256 *.ipa > SHA256SUMS)

# The LC host loads its guest as a library. Keep the Go archive and constructors
# in a separate framework, and resolve the single C entry point only on demand.
mkdir -p out-lc
lcRoot=$(mktemp -d)
lc="$lcRoot/Payload/OpenListDrive.app"
engine="$lc/Frameworks/DriveEngine.framework"
mkdir -p "$engine"
cp -R "$vlcDest" "$lc/Frameworks/"
cp "$app"/{Info.plist,LICENSE,versions.txt,PLAYBACK.txt,COPYING-VLC.txt,AppIcon*.png} "$lc/"
if [[ -d "$app/BookReader" ]]; then
  cp -R "$app/BookReader" "$lc/BookReader"
fi
plutil -replace CFBundleDisplayName -string "OpenList Drive LC" "$lc/Info.plist"
cat > "$engine/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>DriveEngine</string>
<key>CFBundleExecutable</key><string>DriveEngine</string>
<key>CFBundleIdentifier</key><string>io.openlistdrive.mobile.engine</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.3.5</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
</dict></plist>
PLIST
flags=(-target arm64-apple-ios17.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -swift-version 5 -Osize -whole-module-optimization -Xlinker -no_adhoc_codesign)
xcrun --sdk iphoneos swiftc "${flags[@]}" -emit-library -D LIVE_CONTAINER -module-name DriveEngine \
  -Xlinker -install_name -Xlinker @rpath/DriveEngine.framework/DriveEngine \
  -F "$(dirname "$fw")" -framework Openlistlib -framework Security -framework SystemConfiguration \
  -framework CoreFoundation -framework UIKit -framework MobileCoreServices -lsqlite3 -lresolv -lz -lc++ \
  mobile/ios/Core/Engine.swift -o "$engine/DriveEngine"
xcrun --sdk iphoneos swiftc "${flags[@]}" -enable-bare-slash-regex -D LIVE_CONTAINER \
  ${kmpFlags[@]+"${kmpFlags[@]}"} -framework Security -framework SystemConfiguration -framework CoreFoundation -framework UIKit \
  -framework MobileCoreServices -framework QuickLook -framework AVFoundation -framework AVKit -framework MediaPlayer \
  -framework ImageIO -framework WebKit -framework CryptoKit -lsqlite3 -lz -lc++ \
  "${vlcFlags[@]}" mobile/ios/*.swift -o "$lc/OpenListDrive"
for binary in "$lc/OpenListDrive" "$engine/DriveEngine"; do
  xcrun lipo "$binary" -verify_arch arm64
  if codesign -dv "$binary" 2>/dev/null; then codesign --remove-signature "$binary"; fi
done
otool -L "$lc/OpenListDrive" > "$lcRoot/linked"
if grep -E 'DriveEngine|Openlistlib' "$lcRoot/linked"; then exit 1; fi
otool -L "$engine/DriveEngine" > "$lcRoot/engine-linked"
grep -F 'libsqlite3' "$lcRoot/engine-linked"
nm -u "$engine/DriveEngine" > "$lcRoot/engine-imports"
grep -F '_sqlite3_open_v2' "$lcRoot/engine-imports"
nm -gU "$engine/DriveEngine" > "$lcRoot/symbols"
grep -F ' _OLDCoreCommandV1' "$lcRoot/symbols"
# Explicitly verify that the small host executable did not absorb the archive.
test "$(stat -f %z "$lc/OpenListDrive")" -lt 25000000
otool -l "$lc/OpenListDrive" > "$lcRoot/main-load"
grep -F '@loader_path/Frameworks' "$lcRoot/main-load"
nm "$lc/OpenListDrive" > "$lcRoot/main-symbols"
grep -F 'OBJC_CLASS_$_VLCMediaPlayer' "$lcRoot/main-symbols" | head -1
if grep -F 'OpenlistlibDriveInit' "$lcRoot/main-symbols"; then exit 1; fi
test "$(stat -f %z "$engine/DriveEngine")" -gt 25000000
out="$PWD/out-lc/OpenListDrive-LC-full.ipa"
(cd "$lcRoot" && zip -qry "$out" Payload)
python3 mobile/tests/ipa.py "$out" --lc
plutil -replace CFBundleIdentifier -string "test.resign.lc" "$lc/Info.plist"
codesign --force --sign - --timestamp=none "$lc/Frameworks/MobileVLCKit.framework"
codesign --force --sign - --timestamp=none "$engine"
codesign --force --sign - --timestamp=none "$lc"
codesign --verify --deep --strict --verbose=2 "$lc"
(cd out-lc && shasum -a 256 *.ipa > SHA256SUMS)
