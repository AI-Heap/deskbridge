#!/usr/bin/env python3
"""Conservative normal/build dependency notices; metadata may overinclude features."""
import json
import hashlib
import urllib.request
import urllib.error
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
packages, seen = {}, set()
for filename in ('metadata-arm64.json', 'metadata-x86_64.json'):
    metadata = json.loads((root / '.build/cua' / filename).read_text())
    packages.update({p['id']: p for p in metadata['packages']})
    nodes = {n['id']: n for n in metadata['resolve']['nodes']}
    todo = [next(p['id'] for p in metadata['packages'] if p['name'] == 'cua-driver-sdk')]
    visited = set()
    while todo:
        key = todo.pop()
        if key in visited:
            continue
        visited.add(key)
        for dep in nodes[key]['deps']:
            if any(kind['kind'] in (None, 'build') for kind in dep['dep_kinds']):
                todo.append(dep['pkg'])
    seen.update(visited)

revision = 'd9b030a10d4b2e95e627bde6c2066af4383f9afb'
upstream = root / '.build/cua/upstream'
rows, texts = [], []
cache = root / '.build/cua/notice-cache'
cache.mkdir(parents=True, exist_ok=True)
def fetch(url):
    key = cache / hashlib.sha256(url.encode()).hexdigest()
    if key.exists():
        return key.read_bytes()
    with urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent':'@@stem@@Agent-license-build'}), timeout=30) as response:
        data = response.read(4 * 1024 * 1024 + 1)
    if len(data) > 4 * 1024 * 1024:
        raise SystemExit('Oversized public notice metadata')
    key.write_bytes(data)
    return data

def supplemental_notices(package, folder):
    vcs = folder / '.cargo_vcs_info.json'
    repo = (package.get('repository') or '').removesuffix('.git').rstrip('/')
    match = re.fullmatch(r'https://github.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)', repo)
    if not vcs.exists() or not match:
        raise SystemExit('No pinned notice source: '+package['name'])
    info = json.loads(vcs.read_text()); sha = info['git']['sha1']
    if not re.fullmatch(r'[a-f0-9]{40}',sha):
        raise SystemExit('Invalid source revision')
    tree = json.loads(fetch('https://api.github.com/repos/'+match[1]+'/git/trees/'+sha+'?recursive=1'))
    if tree.get('truncated'):
        raise SystemExit('Incomplete upstream license tree')
    package_path = Path(info.get('path_in_vcs',''))
    ancestors = {str(p) for p in [package_path,*package_path.parents]}
    extra = []
    for item in tree['tree']:
        path = Path(item['path'])
        if item['type'] != 'blob' or str(path.parent) not in ancestors:
            continue
        if not path.name.lower().startswith(('license','licence','copying','notice')):
            continue
        url = 'https://raw.githubusercontent.com/'+match[1]+'/'+sha+'/'+item['path']
        extra.append((url,fetch(url)))
    if not extra:
        raise SystemExit('No upstream license text: '+package['name'])
    return extra
for key in sorted(seen, key=lambda k: (packages[k]['name'], packages[k]['version'])):
    package = packages[key]
    name, version = package['name'], package['version']
    license_id = package.get('license')
    if not license_id:
        raise SystemExit('Missing license declaration: ' + name)
    folder = Path(package['manifest_path']).parent
    files = set()
    if package.get('license_file'):
        files.add(folder / package['license_file'])
    for pattern in ('LICENSE*', 'LICENCE*', 'COPYING*', 'NOTICE*', 'license*'):
        files.update(p for p in folder.rglob(pattern) if p.is_file())
    if package.get('source') is None:
        files.update(p for p in upstream.glob('LICENSE*') if p.is_file())
        url = 'https://github.com/trycua/cua/tree/' + revision + '/' + str(folder.relative_to(upstream))
    else:
        url = 'https://crates.io/api/v1/crates/' + name + '/' + version + '/download'
    extra = supplemental_notices(package, folder) if not files else []
    rows.append(dict(name=name, version=version, license=license_id, source_url=url,
                     notice_files=[str(p.relative_to(folder)) if p.is_relative_to(folder) else p.name for p in sorted(files)] + [u for u,_ in extra], repository=package.get('repository')))
    texts.append('\n===== ' + name + ' ' + version + ' | ' + license_id + ' =====\nSource: ' + url + '\n')
    for url,data in extra:
        texts.append('\n--- '+url+' ---\n'+data.decode('utf-8')+'\n')
    for path in sorted(files):
        data = path.read_bytes()
        if len(data) > 1024 * 1024:
            raise SystemExit('Unexpectedly large notice: ' + str(path))
        texts.append('\n--- ' + path.name + ' ---\n' + data.decode('utf-8', errors='replace') + '\n')
output = root / '.build/cua/bundle'
output.mkdir(parents=True, exist_ok=True)
(output / 'CUA-DEPENDENCIES.json').write_text(json.dumps(rows, indent=2) + '\n')
(output / 'CUA-THIRD-PARTY-NOTICES.txt').write_text(
    'Cua SDK pinned ' + revision + '\nConservative dependency inventory, including build dependencies.\n'
    'Unmodified source for each dependency is available at source_url in CUA-DEPENDENCIES.json.\n'
    'MPL-2.0 sources are unmodified; this native SDK is linked as a separate library.\n' + ''.join(texts))
print(json.dumps(dict(packages=len(rows), missing_notice_files=[p['name'] for p in rows if not p['notice_files']])))
