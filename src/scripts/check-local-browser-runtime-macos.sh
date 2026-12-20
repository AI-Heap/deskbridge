#!/bin/sh
# Project-only state, memory preferences, fake UI and standalone official relay.
# Does NOT touch Chrome, actual app defaults, native hosts, Keychain or TCC.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/local-goal-check .build/module-cache
cp tests/local_browser_runtime_native.swift .build/local-goal-check/main.swift
xcrun swiftc -swift-version 5 -module-cache-path .build/module-cache client/Sources/Core.swift \
  client/Sources/SessionChrome.swift -I client/CuaDriverABI client/Sources/CuaDriverRuntime.swift client/Sources/ComputerAutomation.swift client/Sources/ComputerUse.swift client/Sources/BrowserRelayAuth.swift \
  client/Sources/BrowserBridge.swift client/Sources/BrowserBootstrap.swift client/Sources/LocalBrowserRuntime.swift \
  .build/local-goal-check/main.swift -o .build/local-goal-check/native-check > .build/local-goal-check/native-compile.log 2>&1
run_dir=$(mktemp -d "$PWD/.build/local-goal-check/run.XXXXXX")
port=$(.build/browser-fixture-venv/bin/python -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
.build/local-goal-check/native-check "$run_dir" "$PWD/scripts/local-browser" "$port" > .build/local-goal-check/native-run.log 2>&1
cat .build/local-goal-check/native-run.log
