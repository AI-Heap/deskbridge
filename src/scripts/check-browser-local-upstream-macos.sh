#!/bin/sh
# Only project-local synthetic sockets/files. No runtime/package install, defaults,
# native-host registration, Keychain, real Chrome, node, or production relay.
set -eu
cd "$(dirname "$0")/.."
fixture_python=${FIXTURE_PYTHON:-.build/browser-fixture-venv/bin/python}
[ -x "$fixture_python" ] || { echo 'Existing project fixture Python required; nothing installed.' >&2; exit 1; }
mkdir -p .build/browser-local-check .build/module-cache
cp tests/browser_local_upstream_native.swift .build/browser-local-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache client/Sources/BrowserRelayAuth.swift \
    client/Sources/BrowserBridge.swift .build/browser-local-check/main.swift -o .build/browser-local-check/check \
    > .build/browser-local-check/compile.log 2>&1
run_dir=$(mktemp -d "$PWD/.build/browser-local-check/run.XXXXXX")
"$fixture_python" tests/browser_local_upstream_server.py --config-out "$run_dir/config.json" > "$run_dir/server.log" 2>&1 &
fixture_pid=$!
trap 'kill -TERM "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true' EXIT HUP INT TERM
attempt=0
while [ ! -f "$run_dir/config.json" ]; do
    if ! kill -0 "$fixture_pid" 2>/dev/null || [ "$attempt" -ge 30 ]; then cat "$run_dir/server.log"; exit 1; fi
    sleep 0.2
    attempt=$((attempt+1))
done
if ! .build/browser-local-check/check "$run_dir/config.json" "${FIXTURE_MODE:-all}" > "$run_dir/native.log" 2>&1; then
    cat "$run_dir/native.log" "$run_dir/server.log"; exit 1
fi
cat "$run_dir/native.log"
echo "Synthetic evidence retained: $run_dir"
