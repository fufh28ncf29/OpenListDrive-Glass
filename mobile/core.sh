#!/bin/bash
set -euo pipefail
root=$PWD
mkdir -p core
export OPENLIST_VERSION=v4.2.10 OPENLIST_GIT_COMMIT=7c26f1012c2951441233dce4ef309753fc76165d
cd bindings/openlist-lib
echo 'Fetching pinned OpenList source'
curl -fLsS --retry 3 --retry-all-errors "https://codeload.github.com/OpenListTeam/OpenList/tar.gz/$OPENLIST_GIT_COMMIT" -o "$RUNNER_TEMP/core.tar.gz"
tar xzf "$RUNNER_TEMP/core.tar.gz" --strip-components=1
# 4.2.10 uses OpenListTeam/times directly. No legacy times replacement.
# go-highway v0.0.12 lists a local codegen tool as v0.0.0. Its replace
# is not inherited and the tool is not used by either mobile build.
go mod edit -exclude=github.com/ajroetker/go-highway/hwy/goat@v0.0.0
# Embed unified pure-Go Glass Engine directly inside Openlistlib (zero extra dynamic frameworks!)
cp "$root/mobile/shared/glass_engine_openlistlib.go" ./openlistlib/glass_engine_openlistlib.go
go mod edit -replace="github.com/fufh28ncf29/OpenListDrive-Glass/engine-go=$root/engine-go"
go mod edit -require="github.com/fufh28ncf29/OpenListDrive-Glass/engine-go@v0.0.0"
cd scripts
chmod +x *.sh
echo 'Resolving pinned web release'
curl -fsSL --retry 4 --retry-all-errors -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/repos/OpenListTeam/OpenList-Frontend/releases/tags/v4.2.10 -o "$RUNNER_TEMP/frontend.json"
unset GH_TOKEN
export OPENLIST_WEB_VERSION=$(jq -r .tag_name "$RUNNER_TEMP/frontend.json")
asset=$(jq -ec '[.assets[]|select(.name|test("^openlist-frontend-dist-v.*tar.gz$"))][0] // error("frontend missing")' "$RUNNER_TEMP/frontend.json")
url=$(jq -r .browser_download_url <<<"$asset")
test "${url#https://github.com/OpenListTeam/OpenList-Frontend/releases/download/}" != "$url"
echo 'Downloading frontend archive'
curl -fsSL --retry 4 --retry-all-errors "$url" -o "$RUNNER_TEMP/dist.tar.gz"
digest=$(jq -r .digest <<<"$asset")
test "$digest" = "sha256:$(shasum -a 256 "$RUNNER_TEMP/dist.tar.gz" | cut -d' ' -f1)"
mkdir -p ../public/dist
tar xzf "$RUNNER_TEMP/dist.tar.gz" -C ../public/dist
test -f ../public/dist/index.html
echo "$OPENLIST_VERSION $OPENLIST_GIT_COMMIT $url $digest" > "$root/core/versions.txt"
export GOFLAGS="-mod=mod -tags=openlist_embedded"
mobile=v0.0.0-20261210021432-8278c22f72ca
go install golang.org/x/mobile/cmd/gomobile@$mobile
go install golang.org/x/mobile/cmd/gobind@$mobile
go get golang.org/x/mobile/bind@$mobile golang.org/x/mobile/bind/objc@$mobile
gomobile init
go mod download
# gomobile suppresses go list errors and emits an empty go.mod. Verify its input first.
go list -m -json all >/dev/null
if [[ $1 == ios ]]; then
  cd ..
  go mod download github.com/rclone/rclone
  ./scripts/fix_ios_dependencies.sh
  go get golang.org/x/mobile/bind@$mobile golang.org/x/mobile/bind/objc@$mobile
  GOOS=ios GOARCH=arm64 go list -m -json all > /dev/null
  # The default portable SQLite driver fails during initialization in some
  # guest environments. Use the upstream CGO compatibility driver with Apple SQLite.
  ios_tags=ios,mobile,openlist_embedded,sqlite_cgo_compat,libsqlite3,sqlite_omit_load_extension
  GOOS=ios GOARCH=arm64 CGO_ENABLED=1 go list -tags="$ios_tags" -f '{{.GoFiles}}' ./internal/bootstrap | grep -F sqlite_driver_gorm.go
  python3 "$root/mobile/ios/Core/instrument.py"
  gomobile bind -target=ios/arm64 -iosversion=17.0 -tags="$ios_tags" -ldflags="-s -w -X github.com/OpenListTeam/OpenList/v4/internal/conf.Version=$OPENLIST_VERSION -X github.com/OpenListTeam/OpenList/v4/internal/conf.WebVersion=$OPENLIST_WEB_VERSION" ./openlistlib
  cp -R ./*.xcframework "$root/core/"
else
  (cd .. && go test -count=1 ./openlistlib/...)
  GOOS=android GOARCH=arm64 go list -m -json all >/dev/null
  ./gobind.sh debug
  cp ../../android/app/libs/*.aar "$root/core/openlist.aar"
fi
