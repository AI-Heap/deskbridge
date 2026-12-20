#!/bin/sh
# One signed project-only app and two isolated Chrome profiles. No installer.
set -eu
cd "$(dirname "$0")/.."
id=${2:-a2}
case "$id" in ''|*[!a-z0-9]*) exit 64;; esac
test "${#id}" -le 4
root="$PWD/.build/own-extension-live-$id"
app="$root/@@stem@@ Own Browser Check.app"
case "${1:-}" in
build)
    test ! -e "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/module-cache
    cp client/Info.plist "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :@@stem@@OwnFixtureRun string $id" "$app/Contents/Info.plist"
    if [ "${3:-}" = mixed ]; then /usr/libexec/PlistBuddy -c 'Add :@@stem@@OwnFixtureMixed bool true' "$app/Contents/Info.plist"; fi
    cp -R browser-extension "$app/Contents/Resources/browser-extension"
    cp docs/examples/iana-browser-plan.json "$app/Contents/Resources/iana-browser-plan.json"
    cp tests/own_browser_live.swift "$root/main.swift"
    xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache \
        client/Sources/Core.swift client/Sources/SessionChrome.swift -I client/CuaDriverABI client/Sources/CuaDriverRuntime.swift client/Sources/ComputerAutomation.swift client/Sources/ComputerUse.swift \
        client/Sources/BrowserRelayAuth.swift client/Sources/BrowserBridge.swift \
        client/Sources/BrowserBootstrap.swift client/Sources/OwnBrowser.swift \
        "$root/main.swift" -o "$app/Contents/MacOS/@@stem@@Agent" > "$root/live-compile.log" 2>&1
    ./scripts/sign-macos.sh "$app"
    /usr/bin/codesign --verify --deep --strict "$app"
    ;;
run)
    test ! -e ".build/own-ext-$id/pending.json" # Never replay an uncertain real task.
    /usr/bin/open -n -a "$app"
    ;;
*) echo 'Usage: check-own-browser-live-macos.sh build | run' >&2;exit 64;;
esac
