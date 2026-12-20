#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/session-chrome .build/module-cache
cp tests/session_chrome_preview.swift .build/session-chrome/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache client/Sources/SessionChrome.swift \
    .build/session-chrome/main.swift -o .build/session-chrome/preview > .build/session-chrome/compile.log 2>&1
.build/session-chrome/preview "$PWD/.build/session-chrome/previews"
