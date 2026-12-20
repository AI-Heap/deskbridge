#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
root="$PWD/.build/cua-integration-live"
app="$root/@@stem@@ Integration Check.app"
case "${1:-}" in
build)
 test ! -e "$app"
 mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources/ThirdParty/Cua" .build/module-cache
 chmod 700 "$root"
 cp client/Info.plist "$app/Contents/Info.plist"
 receiver="$root/FixtureReceiver.app"
 mkdir -p "$receiver/Contents/MacOS"
 python3 - "$receiver/Contents/Info.plist" <<'PYRECEIVER'
import plistlib,sys
with open(sys.argv[1],"wb") as f: plistlib.dump(dict(CFBundleIdentifier="@@namespace@@.@@lower@@-fixture-target",CFBundleExecutable="FixtureReceiver",CFBundleName="@@stem@@ Fixture Target",CFBundlePackageType="APPL",NSPrincipalClass="NSApplication",LSUIElement=True),f)
PYRECEIVER
 xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache tests/cua_fixture_receiver.swift -o "$receiver/Contents/MacOS/FixtureReceiver" > "$root/receiver-compile.log" 2>&1
 # A new powerless test recipient only, NOT an update/fallback for the agent identity.
 /usr/bin/codesign --force --sign - "$receiver"
 xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache -I client/CuaDriverABI \
  client/Sources/Core.swift client/Sources/SessionChrome.swift client/Sources/ComputerUse.swift \
  client/Sources/ComputerAutomation.swift client/Sources/CuaDriverRuntime.swift tests/cua_live_integration.swift \
  -o "$app/Contents/MacOS/@@stem@@Agent" > "$root/compile.log" 2>&1
 cp .build/cua/bundle/libcua_driver_sdk.dylib "$app/Contents/Frameworks/"
 for name in libcua_driver_sdk.provenance.json CUA-LICENSE.txt CUA-DEPENDENCIES.json CUA-THIRD-PARTY-NOTICES.txt; do
  cp ".build/cua/bundle/$name" "$app/Contents/Resources/ThirdParty/Cua/"
 done
 ./scripts/sign-macos.sh "$app"
 shasum -a 256 tests/cua_live_integration.swift client/Sources/ComputerUse.swift client/Sources/ComputerAutomation.swift client/Sources/CuaDriverRuntime.swift "$app/Contents/MacOS/@@stem@@Agent" "$app/Contents/Frameworks/libcua_driver_sdk.dylib" > "$root/checksums.txt"
 ;;
run)
 id=${2:?Stable ID required};case "$id" in ''|*[!a-z0-9-]*)exit 64;;esac
 test "${#id}" -le 80
 codesign --verify --deep --strict "$app"
 mkdir -p "$root/runs";mkdir -m 700 "$root/runs/$id"
 /usr/bin/open -n -g -a "$app" --args "$root/runs/$id"
 ;;
*) echo "Usage: check-cua-integration-macos.sh build | run STABLE-ID" >&2;exit 64;;
esac
