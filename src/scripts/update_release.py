#!/usr/bin/env python3
"""Signed public release bundle; no device credentials or new signing identity."""
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tarfile
import tempfile

BASE = '@@server@@/updates/'
MAX_SIZE = 512 * 1024 * 1024


def require(condition, message='Invalid release input'):
    if not condition:
        raise ValueError(message)


def validate(release):
    windows = release.get('platform') == 'windows-x64'
    require(release.get('platform') in (None, 'windows-x64'), 'Unsupported release platform')
    pattern = r'[0-9]+\.[0-9]+\.[0-9]+(?:-preview\.[0-9]+)?' if windows else r'[0-9]+\.[0-9]+\.[0-9]+'
    require(re.fullmatch(pattern, release['version']), 'Invalid release input')
    require(type(release['build']) is int and release['build'] > 0, 'Invalid release input')
    require(type(release['size']) is int and 0 < release['size'] <= MAX_SIZE, 'Invalid release input')
    require(re.fullmatch(r'[a-f0-9]{64}', release['sha256']), 'Invalid release input')
    if windows:
        require(type(release['minimum_windows_build']) is int and 17763 <= release['minimum_windows_build'] <= 2147483647, 'Invalid Windows minimum')
        name = f"@@stem@@Agent-{release['version']}-{release['build']}-Setup.exe"
        require(release['url'] == BASE + 'windows/' + name, 'Invalid Windows release URL')
    else:
        require(type(release['minimum_macos']) is int and release['minimum_macos'] >= 13, 'Invalid release input')
        name = f"@@stem@@Agent-{release['version']}-{release['build']}.pkg"
        require(release['url'] == BASE + name, 'Invalid release input')
    return name


def verify(envelope_bytes, public_key):
    require(len(envelope_bytes) <= 16384, 'Invalid release input')
    envelope = json.loads(envelope_bytes)
    payload = base64.b64decode(envelope['payload'], validate=True)
    signature = base64.b64decode(envelope['signature'], validate=True)
    with tempfile.TemporaryDirectory() as tmp:
        sig = Path(tmp) / 'signature'
        sig.write_bytes(signature)
        subprocess.run(['openssl', 'dgst', '-sha256', '-verify', str(public_key),
                        '-signature', str(sig)], input=payload, check=True, capture_output=True)
    release = json.loads(payload)
    validate(release)
    return release


def build_bundle(root):
    info = plistlib.loads((root / 'client/Info.plist').read_bytes())
    version, build = info['CFBundleShortVersionString'], int(info['CFBundleVersion'])
    pkg = root / f'dist/@@stem@@Agent-{version}.pkg'
    proof = json.loads((root / f'.build/release-{version}.json').read_text())
    digest = hashlib.sha256(pkg.read_bytes()).hexdigest()
    require(proof['verified'] and proof['version'] == version and int(proof['build']) == build, 'Invalid release input')
    require(proof['pkg_sha256'] == digest, 'Package changed after release verification')
    require(proof.get('distribution') == 'developer-id' and proof.get('notarized') is True,
            'Public release requires a verified Developer ID + notarized package')
    release = dict(version=version, build=build, size=pkg.stat().st_size, sha256=digest,
                   minimum_macos=13, url=BASE + f'@@stem@@Agent-{version}-{build}.pkg')
    name = validate(release)
    payload = json.dumps(release, sort_keys=True, separators=(',', ':')).encode()
    signature = subprocess.check_output(['openssl', 'dgst', '-sha256', '-sign',
                                         str(root / '.signing/identity.key')], input=payload)
    envelope = json.dumps(dict(payload=base64.b64encode(payload).decode(),
                               signature=base64.b64encode(signature).decode()), separators=(',', ':')).encode()
    # Verify with the pinned public certificate, never merely trust a signing exit code.
    public = subprocess.check_output(['openssl', 'x509', '-in', str(root / 'client/SigningCertificate.pem'), '-pubkey', '-noout'])
    with tempfile.TemporaryDirectory(dir=root / '.build') as tmp:
        pub = Path(tmp) / 'public.pem'; pub.write_bytes(public)
        require(verify(envelope, pub) == release, 'Invalid release input')
    bundle = root / f'dist/@@stem@@Agent-{version}-{build}-update.tar'
    with tarfile.open(bundle, 'w') as archive:
        member = tarfile.TarInfo('latest.json'); member.size = len(envelope); member.mode = 0o644
        archive.addfile(member, io.BytesIO(envelope))
        archive.add(pkg, arcname=name, recursive=False)
    (root / 'dist/update-latest.json').write_bytes(envelope)
    return bundle, release


def main():
    root = Path(__file__).resolve().parents[1]
    bundle, release = build_bundle(root)
    config = root / '.signing/update-publish.json'
    if not config.exists():
        raise SystemExit('Release is signed but NOT published: configure .signing/update-publish.json')
    settings = json.loads(config.read_text())
    # This deployment key is forced-command/restricted on VDSina, not a root key.
    command = ['ssh', '-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10',
               '-o', 'StrictHostKeyChecking=yes', '-o', 'IdentitiesOnly=yes',
               '-o', 'UserKnownHostsFile=' + str(root / '.signing/update-known-hosts'),
               '-i', str(root / '.signing/update-deploy.key'), settings['destination']]
    with bundle.open('rb') as stream:
        subprocess.run(command, stdin=stream, check=True, timeout=300)
    print(json.dumps(dict(published=True, version=release['version'], build=release['build'], url=release['url'])))


if __name__ == '__main__':
    main()
