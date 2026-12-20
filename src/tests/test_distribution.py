import hashlib
import json
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from distribution import settings, requirement, notarize, package, verify_payload
from update_release import build_bundle


class DistributionTest(unittest.TestCase):
    def test_package_checks_its_own_payload_before_returning(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            root = Path(tmp)
            (root / '.build').mkdir()
            pkg = root / '@@name@@.pkg'
            listing = './Applications/@@name@@.app/Contents/MacOS/@@stem@@Agent\n'
            with patch('distribution.run') as build, patch('distribution.subprocess.check_output') as files:
                files.return_value = listing + './Applications/._@@name@@.app\n'
                with self.assertRaisesRegex(ValueError, 'Unexpected package'):
                    package(root, root / 'payload', root / 'scripts', '1', pkg)
                build.assert_called_once()
                files.assert_called_once_with(['/usr/sbin/pkgutil', '--payload-files', str(pkg)], text=True)
                files.return_value = listing
                package(root, root / 'payload', root / 'scripts', '1', pkg)
                self.assertEqual((root / '.build/pkg-payload.txt').read_text(), listing)

    def test_payload_requires_executable_and_rejects_sidecars_and_unrelated_paths(self):
        app = 'Applications/@@name@@.app'
        base = f'.\n./Applications\n{app}\n./{app}/Contents/MacOS/@@stem@@Agent\n'
        with patch('distribution.subprocess.check_output') as files:
            files.return_value = base
            self.assertEqual(verify_payload('test.pkg'), base)
            for bad in ['', app, base + 'Library/other', base + app + '/Contents/._Info.plist',
                        base + app + '/../other', base + app + '.old/Contents']:
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    files.return_value = bad
                    verify_payload('test.pkg')

    def test_project_default_and_public_notary_gate(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            root = Path(tmp)
            self.assertEqual(settings(root)['mode'], 'project')
            with patch('distribution.subprocess.run') as execute:
                with self.assertRaises(ValueError): notarize(root, root / 'not-a-package')
                execute.assert_not_called()

    def test_exact_identities_team_requirement_and_no_ambiguous_names(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            root = Path(tmp); (root / '.signing').mkdir()
            path = root / '.signing/distribution.json'
            config = dict(mode='developer-id', application_identity='A' * 40,
                          installer_identity='B' * 40, team_id='TESTTEAM01')
            path.write_text(json.dumps(config))
            value = requirement(root)
            self.assertTrue(value.startswith('=identifier '), 'codesign literal requirement, not a filename')
            self.assertIn('anchor apple generic', value)
            self.assertIn('certificate leaf[subject.OU] = "TESTTEAM01"', value)
            config['application_identity'] = 'Developer ID Application: Ambiguous'
            path.write_text(json.dumps(config))
            with self.assertRaises(ValueError): settings(root)

    def test_private_or_unnotarized_package_cannot_be_published(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for folder in ('client', 'dist', '.build'): (root / folder).mkdir()
            (root / 'client/Info.plist').write_bytes(plistlib.dumps(dict(CFBundleShortVersionString='0.8.20', CFBundleVersion='34')))
            pkg = root / 'dist/@@stem@@Agent-0.8.20.pkg'; pkg.write_bytes(b'fixture')
            proof = dict(verified=True, version='0.8.20', build='34', pkg_sha256=hashlib.sha256(pkg.read_bytes()).hexdigest())
            for mode, notarized in [('project', False), ('developer-id', False)]:
                proof.update(distribution=mode, notarized=notarized)
                (root / '.build/release-0.8.20.json').write_text(json.dumps(proof))
                with self.assertRaises(ValueError): build_bundle(root)


if __name__ == '__main__': unittest.main()
