#!/bin/bash
set -euo pipefail
adb shell getprop ro.product.cpu.abilist
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
# Test emulator only. The one-time tutorial steals focus from the test activity.
adb shell settings put secure immersive_mode_confirmations confirmed
adb shell cmd overlay list | grep 'cutout.emulation' || true
if adb shell cmd overlay list | grep -q 'com.android.internal.display.cutout.emulation.hole'; then
  adb shell cmd overlay enable --user 0 com.android.internal.display.cutout.emulation.hole
  sleep 3
fi
adb install check/previous.apk
adb shell dumpsys package io.openlistdrive.mobile.stable | grep -F 'versionCode=1 '
adb install -r out/*.apk
adb shell dumpsys package io.openlistdrive.mobile.stable | grep -F "versionCode=$GITHUB_RUN_NUMBER "
echo "Stable APK upgraded in place"
adb install -r check/test.apk
adb shell dumpsys package io.openlistdrive.mobile.stable | grep -E 'versionName|versionCode|primaryCpuAbi'
adb logcat -c
adb shell am instrument -w -r io.openlistdrive.mobile.stable.test/androidx.test.runner.AndroidJUnitRunner | tee result.log
adb logcat -d -s DriveCheck:I AndroidRuntime:E TestRunner:E | tail -120
if ! grep -q 'OK (1 test)' result.log; then
    adb shell uiautomator dump /sdcard/drive.xml || true
    adb shell cat /sdcard/drive.xml | head -c 3800 || true
    exit 1
fi
