#!/bin/sh
# Test-only Python dependency stays in project .build; installed app is native Swift.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/browser-bridge-check .build/module-cache
if [ ! -x .build/browser-fixture-venv/bin/python ]; then
    /usr/bin/python3 -m venv .build/browser-fixture-venv
    .build/browser-fixture-venv/bin/pip install -r server/requirements.txt > .build/browser-fixture-pip.log 2>&1
fi
cp tests/browser_bridge_native.swift .build/browser-bridge-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache client/Sources/BrowserRelayAuth.swift \
    client/Sources/BrowserBridge.swift .build/browser-bridge-check/main.swift -o .build/browser-bridge-check/check \
    > .build/browser-bridge-check/compile.log 2>&1
run_dir=$(mktemp -d "$PWD/.build/browser-bridge-check/run.XXXXXX")
.build/browser-fixture-venv/bin/python tests/browser_bridge_fixture_server.py --config-out "$run_dir/config.json" --listen-port 39031 > "$run_dir/server.log" 2>&1 &
fixture_pid=$!
trap 'kill -TERM "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true; rm -rf "$run_dir"' EXIT HUP INT TERM
attempt=0
while [ ! -f "$run_dir/config.json" ]; do
    if ! kill -0 "$fixture_pid" 2>/dev/null || [ "$attempt" -ge 30 ]; then cat "$run_dir/server.log"; exit 1; fi
    sleep 0.2
    attempt=$((attempt+1))
done
if ! .build/browser-bridge-check/check "$run_dir/config.json" tests/browser_relay_auth_vector.json > .build/browser-bridge-check/last-run.log 2>&1; then
    cat .build/browser-bridge-check/last-run.log
    exit 1
fi
cat .build/browser-bridge-check/last-run.log
