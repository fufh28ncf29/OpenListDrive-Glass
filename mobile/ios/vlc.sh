#!/bin/bash
# Official VideoLAN archive and SHA-256 pinned by the 3.7.3 CocoaPods spec.
set -euo pipefail
mkdir -p vlc
archive="$RUNNER_TEMP/MobileVLCKit.tar.xz"
curl -fLsS --retry 3 --retry-all-errors --max-time 420 https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-3.7.3-319ed2c0-79128878.tar.xz -o "$archive"
echo "0d04059906962ddc9a7bd1ebaa12e1f9ae85eb2466116a97a2f46886dd27a0a9  $archive" | shasum -a 256 -c -
temp=$(mktemp -d)
tar xf "$archive" -C "$temp"
fw=$(find "$temp" -name MobileVLCKit.framework -type d | grep '/ios-arm64[^/]*/' | grep -v simulator | head -1)
cp -R "$fw" vlc/
cp "$(find "$temp" -iname COPYING.txt | head -1)" vlc/COPYING-VLC.txt
file vlc/MobileVLCKit.framework/MobileVLCKit
