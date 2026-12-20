#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/automation-check
swiftc=$(printenv SWIFTC || printf swiftc)
case "$(uname -s)" in
 Darwin) library=.build/automation-check/libfixture.dylib; cc -dynamiclib -pthread -I client/CuaDriverABI tests/cua_abi_fixture.c -o "$library" ;;
 *) library=.build/automation-check/libfixture.so; cc -shared -fPIC -pthread -I client/CuaDriverABI tests/cua_abi_fixture.c -o "$library" ;;
esac
"$swiftc" -swift-version 5 -parse-as-library -I client/CuaDriverABI \
 client/Sources/ComputerAutomation.swift client/Sources/CuaDriverRuntime.swift \
 tests/computer_automation.swift -o .build/automation-check/check
.build/automation-check/check "$PWD/$library"
