#!/bin/bash
set -euo pipefail
umask 077
: "${OPENLIST_ANDROID_SIGNING:?Missing repository signing secret}"
tools=$(ls -d "$ANDROID_HOME"/build-tools/35.* | tail -1)
ks=$(mktemp "$RUNNER_TEMP/drive.XXXXXX")
trap 'rm -f "$ks"' EXIT
export DRIVE_PASS="${OPENLIST_ANDROID_SIGNING%%:*}"
printf '%s' "${OPENLIST_ANDROID_SIGNING#*:}" | base64 --decode > "$ks"
unset OPENLIST_ANDROID_SIGNING
mkdir -p check
sign_apk() {
    "$tools/apksigner" sign --ks "$ks" --ks-type PKCS12 --ks-key-alias openlistdrive --ks-pass env:DRIVE_PASS --v4-signing-enabled false --out "$2" "$1"
    "$tools/apksigner" verify --print-certs "$2" > "$RUNNER_TEMP/cert.txt"
    grep -iF "certificate SHA-256 digest: 16f2d981d50f329a935f37df3d72497b93ae89d0b90fec69ed4d43135c2c3bbd" "$RUNNER_TEMP/cert.txt"
}
sign_apk unsigned/current.apk "out/OpenListDrive-0.3.5-b${GITHUB_RUN_NUMBER}-arm64.apk"
sign_apk unsigned/previous.apk check/previous.apk
sign_apk unsigned/test.apk check/test.apk
unset DRIVE_PASS
"$tools/apksigner" verify --verbose out/*.apk
"$tools/aapt" dump badging out/*.apk > badging.txt
grep -F "package: name='io.openlistdrive.mobile.stable' versionCode='$GITHUB_RUN_NUMBER'" badging.txt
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
