#!/usr/bin/env python3
"""Forced SSH command for one unprivileged release user. No shell/remote paths."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile

from update_release import validate, verify, require


def publish(stream, root, public_key):
    root.mkdir(parents=True, exist_ok=True)
    with (root / '.publish.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with tempfile.TemporaryDirectory(prefix='.incoming-', dir=root) as tmp:
            incoming = Path(tmp)
            with tarfile.open(fileobj=stream, mode='r|') as archive:
                member = archive.next()
                require(member and member.name == 'latest.json' and member.isfile() and member.size <= 16384, 'Invalid release input')
                envelope = archive.extractfile(member).read()
                release = verify(envelope, public_key)
                name = validate(release)
                member = archive.next()
                require(member and member.name == name and member.isfile() and member.size == release['size'], 'Invalid release input')
                package = incoming / name
                with archive.extractfile(member) as source, package.open('wb') as output:
                    shutil.copyfileobj(source, output, 1024 * 1024)
                    output.flush(); os.fsync(output.fileno())
                require(archive.next() is None, 'Unexpected extra files')
            require(package.stat().st_size == release['size'], 'Invalid release input')
            require(hashlib.sha256(package.read_bytes()).hexdigest() == release['sha256'], 'Invalid release input')
            channel = root / 'windows' if release.get('platform') == 'windows-x64' else root
            require(not channel.is_symlink(), 'Invalid channel directory')
            channel.mkdir(exist_ok=True)
            latest = channel / 'latest.json'
            if latest.exists():
                previous = verify(latest.read_bytes(), public_key)
                require(release['build'] >= previous['build'], 'Refusing release rollback')
                if release['build'] == previous['build']:
                    require(release == previous, 'Build number is immutable')
            target = channel / name
            if target.exists():
                require(hashlib.sha256(target.read_bytes()).hexdigest() == release['sha256'], 'Versioned package is immutable')
            else:
                os.chmod(package, 0o644)
                os.replace(package, target)
            # The durable package exists before the atomic pointer becomes visible.
            pointer = incoming / 'latest.json'; pointer.write_bytes(envelope); os.chmod(pointer, 0o644)
            with pointer.open('rb') as output: os.fsync(output.fileno())
            os.replace(pointer, latest)
            directory = os.open(channel, os.O_RDONLY)
            try: os.fsync(directory)
            finally: os.close(directory)
            return dict(published=True, version=release['version'], build=release['build'])


if __name__ == '__main__':
    try:
        print(json.dumps(publish(sys.stdin.buffer, Path('/srv/@@lower@@-agent/updates'),
                                 Path('/etc/@@lower@@-updates-public.pem'))))
    except Exception as error:
        print('Release was not published: ' + type(error).__name__, file=sys.stderr)
        sys.exit(1)
