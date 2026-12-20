#!/usr/bin/env python3
"""Explicit Windows payload inventory. Never includes state, keys or a workspace."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import zipfile

ROOT = Path(__file__).resolve().parents[1]
EXTENSION = ('background.js', 'commands.js', 'debugger.js', 'goal.js', 'identity.json',
             'journal.js', 'manifest.json', 'popup.html', 'popup.js', 'protocol.js', 'README.md')


def build(agent, output, version, number):
    if not re.fullmatch(r'\d+\.\d+\.\d+(?:-preview\.\d+)?', version) or number < 1:
        raise ValueError('Invalid Windows release identity')
    agent = Path(agent)
    data = agent.read_bytes()
    if data[:2] != b'MZ':
        raise ValueError('Native Windows executable required')
    files = {'@@stem@@Agent.exe': data}
    files.update({f'browser-extension/{name}': (ROOT/'browser-extension'/name).read_bytes() for name in EXTENSION})
    manifest = {'product': '@@namespace@@.@@lower@@-agent.windows', 'platform': 'windows-x64',
                'version': version, 'build': number,
                'files': [{'path': name, 'size': len(value), 'sha256': hashlib.sha256(value).hexdigest()}
                          for name, value in sorted(files.items())]}
    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output, 'x', compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr('manifest.json', json.dumps(manifest, separators=(',', ':')))
        for name, value in sorted(files.items()):
            archive.writestr(name, value)
    output.with_suffix('.receipt.json').write_text(json.dumps(manifest, indent=2))
    return {'files': len(files), 'payload_sha256': hashlib.sha256(output.read_bytes()).hexdigest()}


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--agent', required=True)
    p.add_argument('--output', required=True)
    p.add_argument('--version', required=True)
    p.add_argument('--build', required=True, type=int)
    a = p.parse_args()
    print(json.dumps(build(a.agent, a.output, a.version, a.build)))
