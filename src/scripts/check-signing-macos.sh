#!/bin/sh
# Signature/update-identity check only: no installed app, TCC or Keychain edits.
set -eu
cd "$(dirname "$0")/.."
proof_root=$(mktemp -d "$PWD/.build/signing-check.XXXXXX")
for variant in A B; do
    /usr/bin/ditto 'dist/@@name@@.app' "$proof_root/$variant.app"
done
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 999999' "$proof_root/B.app/Contents/Info.plist"
for variant in A B; do ./scripts/sign-macos.sh "$proof_root/$variant.app"; done
expected=$(cat "$proof_root/A.app/Contents/Resources/ExpectedAppRequirement.txt")
for variant in A B; do
    /usr/bin/codesign --verify --deep --strict -R "$expected" "$proof_root/$variant.app"
    /usr/bin/codesign -d -r- "$proof_root/$variant.app" 2>/dev/null > "$proof_root/$variant.requirement"
    /usr/bin/codesign -dv "$proof_root/$variant.app" 2> "$proof_root/$variant.details"
done
cmp "$proof_root/A.requirement" "$proof_root/B.requirement"
hash_a=$(sed -n 's/^CDHash=//p' "$proof_root/A.details")
hash_b=$(sed -n 's/^CDHash=//p' "$proof_root/B.details")
[ -n "$hash_a" ] && [ -n "$hash_b" ] && [ "$hash_a" != "$hash_b" ]
echo 'Two distinct update hashes satisfy the same pinned signing identity and identifier requirement.'
