#!/bin/sh
# Install a pinned, checksum-verified build tool in the project, not the system.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/tools
if [ -x .build/tools/rcodesign ]; then exit 0; fi
case "$(uname -m)" in
    arm64) artifact=apple-codesign-0.29.0-aarch64-apple-darwin.tar.gz
        checksum=d1a532150adaf90048260d76359261aa716abafc45c53c5dc18845029184334a ;;
    *) echo "Provision the pinned rcodesign tool for this build architecture" >&2; exit 1 ;;
esac
curl --fail --location --silent --show-error \
    "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign/0.29.0/$artifact" \
    --output .build/tools/rcodesign.tar.gz
printf '%s  %s\n' "$checksum" .build/tools/rcodesign.tar.gz | shasum -a 256 -c -
mkdir -p .build/tools/unpack
tar -xzf .build/tools/rcodesign.tar.gz -C .build/tools/unpack
find .build/tools/unpack -type f -name rcodesign -exec cp '{}' .build/tools/rcodesign \;
chmod 755 .build/tools/rcodesign
