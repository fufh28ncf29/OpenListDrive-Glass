#!/bin/bash
set -euo pipefail
umask 077
tools=$(ls -d "$ANDROID_HOME"/build-tools/35.* | tail -1)
ks=$(mktemp "$RUNNER_TEMP/drive.XXXXXX.p12")
trap 'rm -f "$ks"' EXIT

PINNED_MODE=0
PERSONAL_MODE=0
if [[ -n "${OPENLIST_PERSONAL_ANDROID_KEYSTORE:-}" ]]; then
    PERSONAL_MODE=1
    export DRIVE_PASS="${OPENLIST_PERSONAL_ANDROID_KEYSTORE%%:*}"
    printf '%s' "${OPENLIST_PERSONAL_ANDROID_KEYSTORE#*:}" | base64 --decode > "$ks"
    unset OPENLIST_PERSONAL_ANDROID_KEYSTORE
    echo "Using persistent OPENLIST_PERSONAL_ANDROID_KEYSTORE (in-place Android upgrades preserved)."
elif [[ -n "${OPENLIST_ANDROID_SIGNING:-}" ]]; then
    PINNED_MODE=1
    export DRIVE_PASS="${OPENLIST_ANDROID_SIGNING%%:*}"
    printf '%s' "${OPENLIST_ANDROID_SIGNING#*:}" | base64 --decode > "$ks"
    unset OPENLIST_ANDROID_SIGNING
else
    echo "No Android signing secret configured; generating ephemeral release signing certificate for CI artifact."
    rm -f "$ks"
    export DRIVE_PASS="openlistdrive-glass-ci"
    keytool -genkeypair -v -keystore "$ks" -storetype PKCS12 -alias openlistdrive \
        -keyalg RSA -keysize 2048 -validity 3650 \
        -storepass "$DRIVE_PASS" -keypass "$DRIVE_PASS" \
        -dname "CN=OpenList Drive Glass, OU=Mobile, O=OpenListDrive, L=Unknown, ST=Unknown, C=US" >/dev/null 2>&1
fi

mkdir -p check out
sign_apk() {
    if [[ "$PERSONAL_MODE" == "1" ]]; then
        "$tools/apksigner" sign --ks "$ks" --ks-type PKCS12 --ks-pass env:DRIVE_PASS --v4-signing-enabled false --out "$2" "$1"
    else
        "$tools/apksigner" sign --ks "$ks" --ks-type PKCS12 --ks-key-alias openlistdrive --ks-pass env:DRIVE_PASS --v4-signing-enabled false --out "$2" "$1"
    fi
    "$tools/apksigner" verify --print-certs "$2" > "$RUNNER_TEMP/cert.txt"
    grep -iF "certificate SHA-256 digest:" "$RUNNER_TEMP/cert.txt" || true
    if [[ "$PINNED_MODE" == "1" ]]; then
        grep -iF "certificate SHA-256 digest: 16f2d981d50f329a935f37df3d72497b93ae89d0b90fec69ed4d43135c2c3bbd" "$RUNNER_TEMP/cert.txt"
    fi
}

sign_apk unsigned/current.apk "out/OpenListDrive-Glass-1.0.0-b${GITHUB_RUN_NUMBER:-1}-arm64.apk"
sign_apk unsigned/previous.apk check/previous.apk
sign_apk unsigned/test.apk check/test.apk
unset DRIVE_PASS
"$tools/apksigner" verify --verbose out/*.apk
"$tools/aapt" dump badging out/*.apk > badging.txt
grep -F "package: name='io.openlistdrive.mobile.stable' versionCode='${GITHUB_RUN_NUMBER:-2}'" badging.txt
grep "versionName='0.3.5'" badging.txt
"$tools/aapt" dump xmltree out/*.apk AndroidManifest.xml > manifest.txt
grep -F 'PlaybackActivity' manifest.txt
unzip -p out/*.apk 'classes*.dex' | strings > dex-strings.txt
for required in PlaybackActivity LocalIndex AlbumScanner; do
    grep -m1 -F "/$required;" dex-strings.txt
done
"$tools/aapt" dump permissions out/*.apk | tee permissions.txt
! grep -E 'READ_MEDIA|READ_EXTERNAL_STORAGE|WRITE_EXTERNAL_STORAGE|MANAGE_EXTERNAL_STORAGE' permissions.txt
unzip -Z1 out/*.apk | grep 'lib/arm64-v8a/.*\.so'
(cd out && sha256sum *.apk > SHA256SUMS)
