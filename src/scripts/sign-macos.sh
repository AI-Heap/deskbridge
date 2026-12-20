#!/bin/sh
# Stable local signing identity, with no Keychain import or trust-settings edit.
set -eu
cd "$(dirname "$0")/.."
app_path=${1:-dist/@@name@@.app}
python3 scripts/distribution.py sign-app "$app_path"
