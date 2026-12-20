#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/controller-check
python3 - <<'PY'
from pathlib import Path
s=Path('client/Sources/ComputerUse.swift').read_text()
protocols=s[s.index('@MainActor protocol DesktopDriver:'):s.index('// Process-addressed input')]
controller=s[s.index('@MainActor final class ComputerUseController {'):]
Path('.build/controller-check/production.swift').write_text("import Foundation\nimport CoreFoundation\n#if canImport(CoreGraphics)\nimport CoreGraphics\n#endif\n"+protocols+controller)
PY
swiftc=$(printenv SWIFTC || printf swiftc)
"$swiftc" -swift-version 5 -parse-as-library -I client/CuaDriverABI \
 client/Sources/ComputerAutomation.swift client/Sources/CuaDriverRuntime.swift \
 tests/computer_controller_portable.swift .build/controller-check/production.swift \
 -o .build/controller-check/check
.build/controller-check/check
