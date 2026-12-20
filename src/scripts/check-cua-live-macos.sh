#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
root="$PWD/.build/cua-native-live"
app="$root/@@stem@@ Cua Check.app"
case "${1:-}" in
build)
 test ! -e "$app"
 test -f .build/cua/bundle/libcua_driver_sdk.dylib
 mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" .build/module-cache
 chmod 700 "$root"
 cp client/Info.plist "$app/Contents/Info.plist"
 xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache -I client/CuaDriverABI \
  client/Sources/ComputerAutomation.swift client/Sources/CuaDriverRuntime.swift tests/cua_live.swift \
  -o "$app/Contents/MacOS/@@stem@@Agent" > "$root/compile.log" 2>&1
 cp .build/cua/bundle/libcua_driver_sdk.dylib "$app/Contents/Frameworks/"
 mkdir -p "$app/Contents/Resources/ThirdParty/Cua"
 for name in libcua_driver_sdk.provenance.json CUA-LICENSE.txt CUA-DEPENDENCIES.json CUA-THIRD-PARTY-NOTICES.txt; do
  cp ".build/cua/bundle/$name" "$app/Contents/Resources/ThirdParty/Cua/"
 done
 ./scripts/sign-macos.sh "$app"
 shasum -a 256 tests/cua_live.swift client/Sources/CuaDriverRuntime.swift "$app/Contents/MacOS/@@stem@@Agent" "$app/Contents/Frameworks/libcua_driver_sdk.dylib" > "$root/checksums.txt"
 ;;
run)
 id=${2:?Stable ID required};case "$id" in ''|*[!a-z0-9-]*)exit 64;;esac
 test "${#id}" -le 80
 codesign --verify --deep --strict "$app"
 mkdir -p "$root/runs";mkdir -m 700 "$root/runs/$id"
 /usr/bin/open -n -a "$app" --args "$root/runs/$id"
 ;;
*)echo 'Usage: check-cua-live-macos.sh build | run STABLE-ID' >&2;exit 64;;
esac
