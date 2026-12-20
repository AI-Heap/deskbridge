#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
./scripts/build-macos.sh
app='dist/@@name@@.app'
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")
payload=$(mktemp -d "$PWD/.build/pkg-root.XXXXXX")
pkg_scripts=$(mktemp -d "$PWD/.build/pkg-scripts.XXXXXX")
trap 'rm -rf "$payload" "$pkg_scripts"' EXIT HUP INT TERM
mkdir -p "$payload/Applications"
# Keep local metadata out of the payload (AppleDouble sidecars).
/usr/bin/ditto --noextattr --norsrc "$app" "$payload/Applications/@@name@@.app"
cp scripts/pkg/preinstall scripts/pkg/postinstall scripts/pkg/runtime.sh "$pkg_scripts/"
cp "$app/Contents/Resources/ExpectedAppRequirement.txt" "$pkg_scripts/SigningRequirement.txt"
printf '%s' "$version" > "$pkg_scripts/version"
printf '%s' "$build" > "$pkg_scripts/build"
for arch in arm64 x86_64; do
    xcrun swiftc -swift-version 5 -target "$arch-apple-macosx13.0" -module-cache-path .build/module-cache \
        scripts/installer-launch.swift -o "$pkg_scripts/launch-$arch"
done
/usr/bin/lipo -create "$pkg_scripts/launch-arm64" "$pkg_scripts/launch-x86_64" -output "$pkg_scripts/launch-client"
rm "$pkg_scripts/launch-arm64" "$pkg_scripts/launch-x86_64"
python3 scripts/distribution.py sign-helper "$pkg_scripts/launch-client"
chmod 755 "$pkg_scripts/preinstall" "$pkg_scripts/postinstall" "$pkg_scripts/launch-client"
python3 scripts/distribution.py package "$payload" "$pkg_scripts" "$version" "dist/@@stem@@Agent-$version.pkg"
# A normal release build is one pipeline, not "build now, publish later".
# Fixture/development packaging can explicitly opt out of PUBLICATION only.
if [ "${@@upper@@_RELEASE_PUBLISH:-1}" = 1 ]; then
    python3 scripts/distribution.py notarize "dist/@@stem@@Agent-$version.pkg"
fi
python3 scripts/verify-release-macos.py
if [ "${@@upper@@_RELEASE_PUBLISH:-1}" = 1 ]; then
    python3 scripts/update_release.py
fi
