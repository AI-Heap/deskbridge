#!/usr/bin/env python3
"""Verify the built release against its package and produce a checked ZIP."""
import hashlib
import base64
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import zipfile
from distribution import requirement, settings, verify_payload


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    root = Path(__file__).resolve().parents[1]
    expected = plistlib.loads((root / 'client/Info.plist').read_bytes())
    version, build = expected['CFBundleShortVersionString'], expected['CFBundleVersion']
    app = root / 'dist/@@name@@.app'
    pkg = root / f'dist/@@stem@@Agent-{version}.pkg'
    exe = app / 'Contents/MacOS/@@stem@@Agent'
    assert run(str(exe), '--version') == version
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    assert info['CFBundleShortVersionString'] == version and info['CFBundleVersion'] == build
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(app))
    expected_requirement = requirement(root)
    run('/usr/bin/codesign', '--verify', '-R', expected_requirement, str(app))
    assert set(run('/usr/bin/lipo', '-archs', str(exe)).split()) == {'arm64', 'x86_64'}
    verify_payload(pkg)
    with tempfile.TemporaryDirectory(prefix='release-verify-', dir=root / '.build') as tmp:
        expanded = Path(tmp) / 'expanded'
        run('/usr/sbin/pkgutil', '--expand-full', str(pkg), str(expanded))
        payload = expanded / 'Payload/Applications/@@name@@.app'
        assert sha(payload / 'Contents/MacOS/@@stem@@Agent') == sha(exe)
        assert (payload / 'Contents/Info.plist').read_bytes() == (app / 'Contents/Info.plist').read_bytes()
        run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(payload))
        run('/usr/bin/codesign', '--verify', '-R', expected_requirement, str(payload))
        browser_files = {'README.md', 'runner.mjs', 'goal.mjs', 'public-policy.mjs',
                         'relay-v2.mjs', 'cdp-adapter.mjs'}
        for bundle in (app, payload):
            assert (bundle / 'Contents/Resources/ExpectedAppRequirement.txt').read_text().strip() == expected_requirement
            assert (bundle / 'Contents/Resources/SigningCertificate.pem').read_bytes() == (root / 'client/SigningCertificate.pem').read_bytes()
            resources = bundle / 'Contents/Resources/local-browser'
            assert {p.name for p in resources.iterdir()} == browser_files
            for name in browser_files:
                assert (resources / name).is_file() and not (resources / name).is_symlink()
                assert (resources / name).read_bytes() == (root / 'scripts/local-browser' / name).read_bytes()
            own_source = root / 'browser-extension'
            own_resources = bundle / 'Contents/Resources/browser-extension'
            assert {p.name for p in own_resources.iterdir()} == {p.name for p in own_source.iterdir()}
            for source in own_source.iterdir():
                assert source.is_file() and not source.is_symlink()
                output = own_resources / source.name
                assert output.is_file() and not output.is_symlink() and output.read_bytes() == source.read_bytes()
            manifest = json.loads((own_resources / 'manifest.json').read_text())
            identity = json.loads((own_resources / 'identity.json').read_text())
            key_hash = hashlib.sha256(base64.b64decode(manifest['key'], validate=True)).hexdigest()[:32]
            assert ''.join(chr(97 + int(c, 16)) for c in key_hash) == identity['extensionId']
            assert identity['nativeHost'] == '@@namespace@@.@@lower@@_browser'
            assert identity['extensionId'] in (root / 'client/Sources/OwnBrowser.swift').read_text()
            assert manifest['manifest_version'] == 3 and 'externally_connectable' not in manifest and 'update_url' not in manifest
        cua_library = app / 'Contents/Frameworks/libcua_driver_sdk.dylib'
        if cua_library.exists():
            notice_files = {'libcua_driver_sdk.provenance.json',
                               'CUA-LICENSE.txt', 'CUA-DEPENDENCIES.json', 'CUA-THIRD-PARTY-NOTICES.txt'}
            for bundle in (app, payload):
                frameworks = bundle / 'Contents/Frameworks'
                notices = bundle / 'Contents/Resources/ThirdParty/Cua'
                for name in notice_files:
                    assert (notices / name).is_file()
                    assert sha(notices / name) == sha(app / 'Contents/Resources/ThirdParty/Cua' / name)
                assert sha(frameworks / 'libcua_driver_sdk.dylib') == sha(cua_library)
                library = frameworks / 'libcua_driver_sdk.dylib'
                assert set(run('/usr/bin/lipo', '-archs', str(library)).split()) == {'arm64', 'x86_64'}
                run('/usr/bin/codesign', '--verify', '--strict', str(library))
                provenance = json.loads((notices / 'libcua_driver_sdk.provenance.json').read_text())
                assert provenance['revision'] == 'd9b030a10d4b2e95e627bde6c2066af4383f9afb'
                assert 'unsigned_sha256' in provenance # final signed payload equality checked above
                dependencies = json.loads((notices / 'CUA-DEPENDENCIES.json').read_text())
                assert dependencies and all(p['license'] and p['source_url'] for p in dependencies)
        for bundle in (app, payload):
            notice = bundle / 'Contents/Resources/ThirdParty/CUA-CURSOR-LICENSE.txt'
            assert notice.read_bytes() == (root / 'client/Resources/ThirdParty/CUA-CURSOR-LICENSE.txt').read_bytes()
        scripts = expanded / 'Scripts'
        for name in ('preinstall', 'postinstall', 'runtime.sh'):
            assert (scripts / name).read_bytes() == (root / 'scripts/pkg' / name).read_bytes()
        assert (scripts / 'version').read_text() == version
        assert (scripts / 'build').read_text() == build
        assert (scripts / 'SigningRequirement.txt').read_text().strip() == expected_requirement
        assert set(run('/usr/bin/lipo', '-archs', str(scripts / 'launch-client')).split()) == {'arm64', 'x86_64'}
        run('/usr/bin/codesign', '--verify', '--strict', str(scripts / 'launch-client'))
    archive = pkg.with_suffix('.zip')
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as output:
        output.write(pkg, pkg.name)
    with zipfile.ZipFile(archive) as output:
        assert output.testzip() is None and output.namelist() == [pkg.name]
        assert hashlib.sha256(output.read(pkg.name)).hexdigest() == sha(pkg)
    notary_path = root / '.build/notarization-proof.json'
    notary = json.loads(notary_path.read_text()) if notary_path.exists() else {}
    notarized = notary.get('status') == 'Accepted' and notary.get('pkg_sha256') == sha(pkg)
    result = dict(version=version, build=build, exe_sha256=sha(exe),
                  pkg_sha256=sha(pkg), zip_sha256=sha(archive), verified=True,
                  distribution=settings(root)['mode'], notarized=notarized)
    (root / f'.build/release-{version}.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))


if __name__ == '__main__':
    main()
