#!/bin/sh
# Optional native dependency build. Never installs/starts the upstream app/daemon.
set -eu
cd "$(dirname "$0")/.."
[ "$(uname -s)" = Darwin ] || { echo 'Cua bundle requires the authorized build Mac' >&2; exit 1; }
revision=d9b030a10d4b2e95e627bde6c2066af4383f9afb
project_root="$PWD"
# Project-owned caches/toolchains; never change the owner's Rust defaults.
export CARGO_HOME="${CARGO_HOME:-$PWD/.build/cua/cargo-home}"
export RUSTUP_HOME="${RUSTUP_HOME:-$PWD/.build/cua/rustup-home}"
source_dir="$PWD/.build/cua/upstream"
mkdir -p .build/cua
command -v rustup >/dev/null || { echo 'Rustup and the project toolchain are required; no runtime installer is run.' >&2; exit 1; }
if [ ! -d "$source_dir/.git" ]; then
    git clone --filter=blob:none --no-checkout https://github.com/trycua/cua.git "$source_dir"
    git -C "$source_dir" sparse-checkout set libs/cua-driver libs/cua/crates
    git -C "$source_dir" checkout --detach "$revision"
fi
[ "$(git -C "$source_dir" rev-parse HEAD)" = "$revision" ] || { echo 'Unexpected Cua revision; refusing overwrite' >&2; exit 1; }
[ -z "$(git -C "$source_dir" status --porcelain)" ] || { echo 'Cua checkout has local changes; preserved, build refused' >&2; exit 1; }
# Cargo parses path-dependency workspace manifests even for unbuilt CLI members.
git -C "$source_dir" sparse-checkout set libs/cua-driver libs/cua/crates
cmp client/CuaDriverABI/cua_driver_abi.h "$source_dir/libs/cua-driver/rust/include/cua_driver_abi.h"
# Homebrew cargo/rustc are not rustup proxies. Pin both executables, not
# merely RUSTUP_TOOLCHAIN, otherwise Cargo may compile with the system rustc.
export RUSTC="$(rustup which --toolchain 1.97.1 rustc)"
export RUSTDOC="$(rustup which --toolchain 1.97.1 rustdoc)"
cargo_bin="$(rustup which --toolchain 1.97.1 cargo)"
linker_mode="${@@upper@@_CUA_LINKER:-apple}"
case "$linker_mode" in
 apple) ;;
 rust-lld)
    test -n "${SDKROOT:-}" && test -d "$SDKROOT/usr/lib/swift" || { echo "Select an existing compatible SDKROOT explicitly" >&2; exit 1; }
    host=$("$RUSTC" -vV | sed -n "s/^host: //p")
    rust_lld="$(dirname "$RUSTC")/../lib/rustlib/$host/bin/rust-lld"
    test -x "$rust_lld"
    mkdir -p .build/cua/tools
    export @@upper@@_CUA_LLD="$project_root/.build/cua/tools/ld64.lld"
    if [ -e "$@@upper@@_CUA_LLD" ] || [ -L "$@@upper@@_CUA_LLD" ]; then
        python3 -c 'from pathlib import Path; import sys; assert Path(sys.argv[1]).is_symlink() and Path(sys.argv[1]).resolve() == Path(sys.argv[2]).resolve(), "Foreign linker preserved"' "$@@upper@@_CUA_LLD" "$rust_lld"
    else
        ln -s "$rust_lld" "$@@upper@@_CUA_LLD"
    fi
    ;;
 *) echo "Unsupported @@upper@@_CUA_LINKER" >&2; exit 1 ;;
esac
for arch in aarch64-apple-darwin x86_64-apple-darwin; do
    if [ "$linker_mode" = rust-lld ]; then
        (cd "$source_dir/libs/cua-driver/rust" && MACOSX_DEPLOYMENT_TARGET=13.0 \
            CARGO_TARGET_DIR="$project_root/.build/cua/target" "$cargo_bin" rustc --locked --release -p cua-driver-sdk --target "$arch" -- \
            -C "linker=$project_root/scripts/cua-clang-linker.py")
    else
        (cd "$source_dir/libs/cua-driver/rust" && MACOSX_DEPLOYMENT_TARGET=13.0 \
            CARGO_TARGET_DIR="$project_root/.build/cua/target" "$cargo_bin" build --locked --release -p cua-driver-sdk --target "$arch")
    fi
done
mkdir -p .build/cua/bundle
/usr/bin/lipo -create .build/cua/target/aarch64-apple-darwin/release/libcua_driver_sdk.dylib \
    .build/cua/target/x86_64-apple-darwin/release/libcua_driver_sdk.dylib \
    -output .build/cua/bundle/libcua_driver_sdk.dylib
/usr/bin/install_name_tool -id @rpath/libcua_driver_sdk.dylib .build/cua/bundle/libcua_driver_sdk.dylib
/usr/bin/lipo -archs .build/cua/bundle/libcua_driver_sdk.dylib > .build/cua/architectures.txt
/usr/bin/otool -L .build/cua/bundle/libcua_driver_sdk.dylib > .build/cua/dependencies.txt
# Do not silently distribute an unbundled third-party dynamic runtime.
python3 - <<'PY'
from pathlib import Path
import hashlib,json,ctypes,os
p=Path('.build/cua/bundle/libcua_driver_sdk.dylib')
assert set(Path('.build/cua/architectures.txt').read_text().split()) == {'arm64','x86_64'}, 'Cua library must be universal'
for line in Path('.build/cua/dependencies.txt').read_text().splitlines()[1:]:
    if line.startswith(str(p)+' (architecture ') and line.endswith('):'):
        continue
    dep=line.strip().split(' (',1)[0]
    if not dep.startswith(('/usr/lib/','/System/Library/','@rpath/libcua_driver_sdk.dylib')):
        raise SystemExit('Unreviewed dynamic dependency: '+dep)
# Compilation and signing are not proof that dyld can load this host slice.
ctypes.CDLL(str(p.resolve()))
p.with_suffix('.provenance.json').write_text(json.dumps({'repository':'https://github.com/trycua/cua',
    'revision':'d9b030a10d4b2e95e627bde6c2066af4383f9afb','unsigned_sha256':hashlib.sha256(p.read_bytes()).hexdigest(),
    'linker':os.environ.get('@@upper@@_CUA_LINKER','apple'),'sdkroot':os.environ.get('SDKROOT','xcode-default'),
    'scope':'observation-only; native input, raw scripts and browser mutations disabled'},indent=2)+'\n')
PY
cp client/CuaDriverABI/LICENSE .build/cua/bundle/CUA-LICENSE.txt
(cd "$source_dir/libs/cua-driver/rust" && "$cargo_bin" metadata --locked \
    --format-version 1 --filter-platform aarch64-apple-darwin > "$project_root/.build/cua/metadata-arm64.json")
(cd "$source_dir/libs/cua-driver/rust" && "$cargo_bin" metadata --locked \
    --format-version 1 --filter-platform x86_64-apple-darwin > "$project_root/.build/cua/metadata-x86_64.json")
python3 scripts/inventory-cua-licenses.py
