#!/bin/sh
# Project-only compile + injected I/O. No network, real credentials, app launch,
# Keychain/defaults/native host/node/runtime changes, or package installation.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/transport-liveness-check .build/module-cache
cp tests/transport_liveness_native.swift .build/transport-liveness-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache \
    client/Sources/Transport.swift .build/transport-liveness-check/main.swift \
    -o .build/transport-liveness-check/check > .build/transport-liveness-check/compile.log 2>&1
.build/transport-liveness-check/check > .build/transport-liveness-check/run.log 2>&1 || {
    cat .build/transport-liveness-check/run.log; exit 1
}
cat .build/transport-liveness-check/run.log
