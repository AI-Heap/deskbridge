#!/bin/sh
# No system settings, permission dialogs, network connection or screen capture.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/permissions-check .build/module-cache
cp tests/permissions_smoke.swift .build/permissions-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache \
    client/Sources/Core.swift client/Sources/SessionChrome.swift -I client/CuaDriverABI client/Sources/CuaDriverRuntime.swift client/Sources/ComputerAutomation.swift client/Sources/ComputerUse.swift client/Sources/Permissions.swift \
    .build/permissions-check/main.swift -o .build/permissions-check/smoke \
    > .build/permissions-check/compile.log 2>&1
.build/permissions-check/smoke "$PWD/.build/permissions-check/fixtures"
