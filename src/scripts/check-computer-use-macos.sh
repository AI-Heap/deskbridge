#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/computer-check .build/module-cache
cp tests/computer_use_smoke.swift .build/computer-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache client/Sources/Core.swift \
    client/Sources/SessionChrome.swift -I client/CuaDriverABI client/Sources/CuaDriverRuntime.swift client/Sources/ComputerAutomation.swift client/Sources/ComputerUse.swift .build/computer-check/main.swift -o .build/computer-check/smoke \
    > .build/computer-check/compile.log 2>&1
.build/computer-check/smoke "$PWD/.build/computer-check/fixtures"
