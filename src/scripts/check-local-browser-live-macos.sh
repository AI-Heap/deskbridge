#!/bin/sh
# Explicit opt-in real browser acceptance. Project-only signed AppKit target;
# never installs, starts production services, alters grants or restarts Chrome.
set -eu
cd "$(dirname "$0")/.."
root="$PWD/.build/native-browser-live-proof"
app="$root/@@stem@@ Browser Live.app"
case "${1:-}" in
build)
    mkdir -p "$root" .build/module-cache
    chmod 700 "$root"
    test ! -e "$app" # Preserve a previously signed candidate and its evidence.
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp client/Info.plist "$app/Contents/Info.plist"
    cp -R scripts/local-browser "$app/Contents/Resources/local-browser"
    cp docs/examples/iana-browser-plan.json "$app/Contents/Resources/iana-browser-plan.json"
    cp tests/local_browser_live.swift "$root/main.swift"
    xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache \
        client/Sources/Core.swift client/Sources/SessionChrome.swift -I client/CuaDriverABI client/Sources/CuaDriverRuntime.swift client/Sources/ComputerAutomation.swift client/Sources/ComputerUse.swift \
        client/Sources/BrowserRelayAuth.swift client/Sources/BrowserBridge.swift \
        client/Sources/BrowserBootstrap.swift client/Sources/LocalBrowserRuntime.swift \
        "$root/main.swift" -o "$app/Contents/MacOS/@@stem@@Agent" > "$root/compile.log" 2>&1
    ./scripts/sign-macos.sh "$app"
    /usr/bin/codesign -d -r- --verbose=4 "$app" > "$root/signature.txt" 2>&1
    shasum -a 256 client/Sources/Core.swift client/Sources/SessionChrome.swift client/CuaDriverABI/cua_driver_abi.h client/CuaDriverABI/module.modulemap client/Sources/CuaDriverRuntime.swift client/Sources/ComputerAutomation.swift client/Sources/ComputerUse.swift \
        client/Sources/BrowserRelayAuth.swift client/Sources/BrowserBridge.swift client/Sources/BrowserBootstrap.swift \
        client/Sources/LocalBrowserRuntime.swift tests/local_browser_live.swift scripts/check-local-browser-live-macos.sh \
        client/Info.plist scripts/local-browser/*.mjs docs/examples/iana-browser-plan.json > "$root/source-sha256.txt"
    shasum -a 256 "$app/Contents/MacOS/@@stem@@Agent" "$app/Contents/Resources/local-browser/"*.mjs > "$root/bundle-sha256.txt"
    ;;
run)
    id=${2:?Stable request ID required}
    case "$id" in ''|*[!a-z0-9-]*) exit 64;; esac
    test "${#id}" -le 80
    /usr/bin/codesign --verify --deep --strict "$app"
    /usr/bin/codesign --verify -R "$(cat client/SigningRequirement.txt)" "$app"
    mkdir -p "$root/runs"
    chmod 700 "$root/runs"
    mkdir -m 700 "$root/runs/$id" # Existing request MUST NOT be replayed.
    cp docs/examples/iana-browser-plan.json "$root/runs/$id/plan.json"
    chmod 600 "$root/runs/$id/plan.json"
    /usr/bin/open -n -a "$app" --args "$root/runs/$id"
    ;;
*) echo 'Usage: check-local-browser-live-macos.sh build | run STABLE-ID' >&2; exit 64;;
esac
