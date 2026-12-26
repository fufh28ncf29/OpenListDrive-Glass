#!/bin/bash
set -euo pipefail
mkdir -p out mobile/android/src/main/assets
cp mobile/PLAYBACK.txt mobile/LICENSE core/versions.txt mobile/android/src/main/assets/
mkdir -p mobile/android/src/androidTest/assets
if [[ ${GITHUB_ACTIONS:-} == true ]] && ! command -v ffmpeg >/dev/null; then
  sudo apt-get update -qq
  sudo apt-get install -y --no-install-recommends ffmpeg
fi
# Generated in test assets only, never in the distributed app.
if command -v ffmpeg >/dev/null; then
  ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc2=size=480x216:rate=12" -t 45 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -movflags +faststart -y mobile/android/src/androidTest/assets/fixture.mp4
  ffmpeg -hide_banner -loglevel error -y -i mobile/android/src/androidTest/assets/fixture.mp4 -t 20 -c copy mobile/android/src/androidTest/assets/fixture.mkv
fi
gradle --no-daemon -p mobile/android testDebugUnitTest assembleRelease assembleDebugAndroidTest
mkdir -p unsigned
cp "$(find mobile/android/build/outputs/apk/release -name '*.apk' -print -quit)" unsigned/current.apk
python3 scripts/check-reader-package.py unsigned/current.apk
cp "$(find mobile/android/build/outputs/apk/androidTest -name '*.apk' -print -quit)" unsigned/test.apk
# The emulator starts with the same release configuration and a lower versionCode.
gradle --no-daemon -p mobile/android -PdriveCode=1 assembleRelease
cp "$(find mobile/android/build/outputs/apk/release -name '*.apk' -print -quit)" unsigned/previous.apk
