#!/usr/bin/env python3
"""Prepare/verify a Windows update without moving the pinned private signing key."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import tarfile
from update_release import BASE, require, validate, verify


def prepare(setup, receipt):
    proof = json.loads(receipt.read_text())
    require(proof.get('native_verified') is True, 'Native Windows acceptance is required')
    require(proof['selftest']['failed'] == 0 and proof['selftest']['passed'] > 0, 'Windows self-tests failed')
    require(proof['selftest']['version'] == proof['version'], 'Wrong self-test artifact')
    require(proof['installation']['installed'] is True and proof['installation']['build'] == proof['build'], 'Wrong installed payload')
    require(proof['agent_sha256'] == proof['installed_agent_sha256'], 'Installed agent differs')
    digest = hashlib.sha256(setup.read_bytes()).hexdigest()
    require(digest == proof['setup_sha256'], 'Setup changed after Windows acceptance')
    value = dict(platform='windows-x64', version=proof['version'], build=proof['build'],
                 minimum_windows_build=17763, size=setup.stat().st_size, sha256=digest,
                 url=BASE + f"windows/@@stem@@Agent-{proof['version']}-{proof['build']}-Setup.exe")
    validate(value)
    return json.dumps(value, sort_keys=True, separators=(',', ':')).encode()


def bundle(setup, envelope, public_key, output):
    value = verify(envelope.read_bytes(), public_key)
    require(value.get('platform') == 'windows-x64', 'Wrong update channel')
    require(setup.stat().st_size == value['size'] and hashlib.sha256(setup.read_bytes()).hexdigest() == value['sha256'], 'Setup differs from signed manifest')
    with output.open('xb') as target, tarfile.open(fileobj=target, mode='w') as archive:
        raw = envelope.read_bytes(); member = tarfile.TarInfo('latest.json'); member.size = len(raw); member.mode = 0o644
        archive.addfile(member, io.BytesIO(raw)); archive.add(setup, arcname=validate(value), recursive=False)
    return value


def main():
    p = argparse.ArgumentParser(description=__doc__); sub = p.add_subparsers(dest='action', required=True)
    prepare_p = sub.add_parser('prepare'); prepare_p.add_argument('--setup', type=Path, required=True); prepare_p.add_argument('--receipt', type=Path, required=True); prepare_p.add_argument('--output', type=Path, required=True)
    b = sub.add_parser('bundle'); b.add_argument('--setup', type=Path, required=True); b.add_argument('--envelope', type=Path, required=True); b.add_argument('--public-key', type=Path, required=True); b.add_argument('--output', type=Path, required=True)
    a = p.parse_args()
    if a.action == 'prepare':
        raw = prepare(a.setup, a.receipt)
        with a.output.open('xb') as f: f.write(raw)
        print(raw.decode())
    else: print(json.dumps(bundle(a.setup, a.envelope, a.public_key, a.output)))


if __name__ == '__main__': main()
