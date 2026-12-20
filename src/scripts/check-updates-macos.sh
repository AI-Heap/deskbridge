#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/updater-check
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache \
    client/Sources/Updates.swift tests/updates_native.swift -o .build/updater-check/check
# Use the signed real release; this check never launches a production client,
# reads pairing/Keychain or opens Installer.
.build/updater-check/check client/SigningCertificate.pem "$@"
