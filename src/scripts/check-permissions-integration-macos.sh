#!/bin/sh
# Compile actual AppDelegate and controllers with isolated settings and callbacks.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/permissions-integration .build/module-cache
python3 - <<'PY'
from pathlib import Path
source = Path('client/Sources/main.swift').read_text()
assert source.count('let args = CommandLine.arguments') == 1
Path('.build/permissions-integration/AppDelegate.swift').write_text(source.split('let args = CommandLine.arguments', 1)[0])
PY
cp tests/permissions_integration.swift .build/permissions-integration/main.swift
set --
for source in client/Sources/*.swift; do
    if [ "$source" != client/Sources/main.swift ]; then set -- "$@" "$source"; fi
done
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache -I client/CuaDriverABI \
    "$@" .build/permissions-integration/AppDelegate.swift .build/permissions-integration/main.swift \
    -o .build/permissions-integration/check > .build/permissions-integration/compile.log 2>&1
.build/permissions-integration/check "$PWD/.build/permissions-integration/fixtures"
