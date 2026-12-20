#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/browser-bootstrap-check .build/module-cache
cp tests/browser_bootstrap_smoke.swift .build/browser-bootstrap-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache client/Sources/BrowserRelayAuth.swift \
    client/Sources/BrowserBootstrap.swift .build/browser-bootstrap-check/main.swift -o .build/browser-bootstrap-check/check \
    > .build/browser-bootstrap-check/compile.log 2>&1
.build/browser-bootstrap-check/check "$PWD/.build/browser-bootstrap-check/fixtures"
