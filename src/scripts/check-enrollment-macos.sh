#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/enrollment-check .build/module-cache
cp tests/enrollment_smoke.swift .build/enrollment-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache client/Sources/Core.swift client/Sources/SessionChrome.swift -I client/CuaDriverABI client/Sources/CuaDriverRuntime.swift client/Sources/ComputerAutomation.swift client/Sources/ComputerUse.swift \
    client/Sources/Enrollment.swift .build/enrollment-check/main.swift -o .build/enrollment-check/smoke \
    > .build/enrollment-check/compile.log 2>&1
.build/enrollment-check/smoke "$PWD/.build/enrollment-check/fixtures"
