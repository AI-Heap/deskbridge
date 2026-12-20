#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Hermetic fake transport only. Never invoke the Cua engine or touch real browsers.
if [[ -n "${SWIFTC:-}" ]]; then
    compiler="$SWIFTC"
elif [[ -x .build/swift/usr/bin/swiftc ]]; then
    compiler=.build/swift/usr/bin/swiftc
else
    compiler="$(command -v swiftc)"
fi
mkdir -p .build
work="$(mktemp -d .build/cua-browser-check.XXXXXX)"
trap 'rm -rf "$work"' EXIT
"$compiler" -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -parse-as-library client/Sources/CuaBrowser.swift tests/cua_browser.swift -o "$work/tests"
if command -v timeout >/dev/null 2>&1; then
    timeout 30 "$work/tests"
else
    "$work/tests"
fi
