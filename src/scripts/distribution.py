#!/usr/bin/env python3
"""Apple distribution signing/notarization; never exports keys or bypasses ACLs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile


def settings(root):
    path = root / '.signing/distribution.json'
    value = json.loads(path.read_text()) if path.exists() else dict(mode='project')
    mode = os.environ.get('@@upper@@_SIGNING_MODE', value.get('mode', 'project'))
    if mode not in ('project', 'developer-id'):
        raise ValueError('Unsupported signing mode')
    value['mode'] = mode
    if mode == 'developer-id':
        for name in ('application_identity', 'installer_identity'):
            if not re.fullmatch(r'[0-9A-Fa-f]{40}', value.get(name, '')):
                raise ValueError('Configure exact Developer ID certificate hashes, not ambiguous names')
        if not re.fullmatch(r'[A-Z0-9]{10}', value.get('team_id', '')):
            raise ValueError('Missing Apple developer team')
    return value


def requirement(root, config=None):
    config = config or settings(root)
    if config['mode'] == 'project':
        return (root / 'client/SigningRequirement.txt').read_text().strip()
    return ('=identifier "@@namespace@@.@@lower@@-agent" and anchor apple generic and '
            'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
            'certificate leaf[subject.OU] = "' + config['team_id'] + '"')


def run(*command):
    subprocess.run([str(x) for x in command], check=True)


def receipt(path, value):
    descriptor, temporary = tempfile.mkstemp(prefix='.notary-', dir=path.parent)
    with os.fdopen(descriptor, 'w') as output:
        json.dump(value, output)
        output.flush(); os.fsync(output.fileno())
    os.replace(temporary, path)
    directory = os.open(path.parent, os.O_RDONLY)
    try: os.fsync(directory)
    finally: os.close(directory)


def sign_app(root, app):
    config = settings(root)
    expected = requirement(root, config)
    # Package verification and postinstall use this exact build-time requirement.
    resource = app / 'Contents/Resources/ExpectedAppRequirement.txt'
    resource.write_text(expected + '\n')
    if config['mode'] == 'developer-id':
        library = app / 'Contents/Frameworks/libcua_driver_sdk.dylib'
        if library.exists():
            sign_helper(root, library, config)
        run('/usr/bin/codesign', '--force', '--options', 'runtime', '--timestamp',
            '--sign', config['application_identity'], '--entitlements', root / 'client/@@stem@@Agent.entitlements', app)
    else:
        key = root / '.signing/identity.key'
        if not key.is_file():
            raise ValueError('Missing persistent project identity; no ad-hoc fallback')
        run(root / 'scripts/prepare-signing-macos.sh')
        req = root / '.build/signing-requirement.bin'
        run('/usr/bin/csreq', '-r', expected, '-b', req)
        with (root / '.build/signing.log').open('w') as output:
            subprocess.run([str(root / '.build/tools/rcodesign'), 'sign', '--config-file', '/dev/null',
                            '--pem-file', str(root / 'client/SigningCertificate.pem'), '--pem-file', str(key),
                            '--code-requirements-file', str(req), '--entitlements-xml-file',
                            str(root / 'client/@@stem@@Agent.entitlements'), '--timestamp-url', 'none', str(app)],
                           check=True, stdout=output, stderr=subprocess.STDOUT)
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
    run('/usr/bin/codesign', '--verify', '-R', expected, app)


def sign_helper(root, file, config=None):
    config = config or settings(root)
    if config['mode'] == 'developer-id':
        run('/usr/bin/codesign', '--force', '--options', 'runtime', '--timestamp',
            '--sign', config['application_identity'], file)
    else:
        run('/usr/bin/codesign', '--force', '--sign', '-', file)


def verify_payload(package):
    """Use the same checks immediately after packaging and on the final PKG."""
    listing = subprocess.check_output(['/usr/sbin/pkgutil', '--payload-files', str(package)], text=True)
    app = 'Applications/@@name@@.app'
    executable = app + '/Contents/MacOS/@@stem@@Agent'
    found = False
    for line in listing.splitlines():
        path = line.removeprefix('./')
        if path in ('.', 'Applications', app):
            continue
        if not path.startswith(app + '/') or any(
            part in ('', '.', '..') or part.startswith('._') for part in path.split('/')
        ):
            raise ValueError(f'Unexpected package payload entry: {line!r}')
        if path == executable:
            found = True
    if not found:
        raise ValueError('Package payload is missing the @@stem@@Agent executable')
    return listing


def package(root, payload, scripts, version, output):
    config = settings(root)
    command = ['/usr/bin/pkgbuild', '--root', str(payload), '--component-plist', str(root / 'client/pkg-components.plist'),
               '--scripts', str(scripts), '--install-location', '/', '--identifier', '@@namespace@@.@@lower@@-agent.pkg',
               '--version', version]
    if config['mode'] == 'developer-id':
        command += ['--sign', config['installer_identity'], '--timestamp']
    run(*command, output)
    listing = verify_payload(output)
    (root / '.build/pkg-payload.txt').write_text(listing)


def notarize(root, package):
    config = settings(root)
    if config['mode'] != 'developer-id':
        raise ValueError('Public releases require Developer ID and notarization; project signing is fixture-only')
    profile = config.get('notary_profile', '')
    if not profile or len(profile) > 100:
        raise ValueError('Configure a notarytool keychain profile; never pass passwords in build arguments')
    digest = hashlib.sha256(package.read_bytes()).hexdigest()
    state_path = root / f'.build/notary-upload-{digest}.json'
    log = root / '.build/notarization-result.json'
    if state_path.exists():
        state = json.loads(state_path.read_text())
        if not state.get('id'):
            raise ValueError('Previous submission outcome unknown. Inspect Apple history before any new submission')
        submission = state['id']
    else:
        # Confirm the configured login before an upload. No credentials are printed.
        subprocess.run(['xcrun', 'notarytool', 'history', '--keychain-profile', profile,
                        '--output-format', 'json'], stdout=subprocess.DEVNULL, check=True)
        receipt(state_path, dict(status='requesting', sha256=digest))
        with log.open('w') as output:
            result = subprocess.run(['xcrun', 'notarytool', 'submit', str(package), '--keychain-profile', profile,
                                     '--output-format', 'json'], stdout=output, stderr=subprocess.STDOUT)
        if result.returncode:
            raise ValueError('Submission not confirmed. Inspect log/history; do not blindly resubmit')
        answer = json.loads(log.read_text())
        submission = answer['id']
        receipt(state_path, dict(id=submission, sha256=digest, status='submitted'))
    # A retry waits/observes the same receipt, never creates another upload.
    with log.open('w') as output:
        result = subprocess.run(['xcrun', 'notarytool', 'wait', submission, '--keychain-profile', profile,
                                 '--timeout', '20m', '--output-format', 'json'],
                                stdout=output, stderr=subprocess.STDOUT)
    if result.returncode:
        raise ValueError('Notarization pending/failed; inspect the saved receipt. Release NOT published')
    answer = json.loads(log.read_text())
    if answer.get('status') != 'Accepted':
        raise ValueError('Apple did not accept this release; no publication')
    run('xcrun', 'stapler', 'staple', package)
    run('xcrun', 'stapler', 'validate', package)
    run('/usr/sbin/spctl', '--assess', '--type', 'install', '--verbose=2', package)
    (root / '.build/notarization-proof.json').write_text(json.dumps(dict(
        status='Accepted', id=submission, package=str(package), team_id=config['team_id'],
        pkg_sha256=hashlib.sha256(package.read_bytes()).hexdigest())))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['sign-app', 'sign-helper', 'package', 'notarize'])
    parser.add_argument('arguments', nargs='+')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    if args.action == 'sign-app': sign_app(root, Path(args.arguments[0]))
    elif args.action == 'sign-helper': sign_helper(root, Path(args.arguments[0]))
    elif args.action == 'notarize': notarize(root, Path(args.arguments[0]))
    else:
        payload, scripts, version, output = args.arguments
        package(root, Path(payload), Path(scripts), version, Path(output))


if __name__ == '__main__':
    main()
