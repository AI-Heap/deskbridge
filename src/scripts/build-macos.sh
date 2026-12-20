#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build dist
if ! xcodebuild -project client/@@stem@@Agent.xcodeproj -scheme @@stem@@Agent -configuration Release -derivedDataPath "$PWD/.build/xcode" CODE_SIGNING_ALLOWED=NO build > .build/xcode-build.log 2>&1; then
    tail -100 .build/xcode-build.log
    exit 1
fi
/usr/bin/ditto '.build/xcode/Build/Products/Release/@@name@@.app' 'dist/@@name@@.app'
mkdir -p 'dist/@@name@@.app/Contents/Resources/ThirdParty'
cp client/Resources/ThirdParty/CUA-CURSOR-LICENSE.txt 'dist/@@name@@.app/Contents/Resources/ThirdParty/'
# ditto merges an existing generated app. Never carry a stale optional runtime
# from a previous opt-in build into the normal build.
rm -f 'dist/@@name@@.app/Contents/Frameworks/libcua_driver_sdk.dylib' \
    'dist/@@name@@.app/Contents/Frameworks/libcua_driver_sdk.provenance.json' \
    'dist/@@name@@.app/Contents/Frameworks/CUA-LICENSE.txt' \
    'dist/@@name@@.app/Contents/Frameworks/CUA-DEPENDENCIES.json' \
    'dist/@@name@@.app/Contents/Frameworks/CUA-THIRD-PARTY-NOTICES.txt'
rm -rf 'dist/@@name@@.app/Contents/Resources/ThirdParty/Cua'
if [ "$(printenv @@upper@@_WITH_CUA || true)" = 1 ]; then
    ./scripts/build-cua-macos.sh
    mkdir -p 'dist/@@name@@.app/Contents/Frameworks'
    cp .build/cua/bundle/libcua_driver_sdk.dylib 'dist/@@name@@.app/Contents/Frameworks/'
    mkdir -p 'dist/@@name@@.app/Contents/Resources/ThirdParty/Cua'
    for name in libcua_driver_sdk.provenance.json CUA-LICENSE.txt CUA-DEPENDENCIES.json CUA-THIRD-PARTY-NOTICES.txt; do
        cp ".build/cua/bundle/$name" 'dist/@@name@@.app/Contents/Resources/ThirdParty/Cua/'
    done
fi
./scripts/sign-macos.sh 'dist/@@name@@.app'
'dist/@@name@@.app/Contents/MacOS/@@stem@@Agent' --version
