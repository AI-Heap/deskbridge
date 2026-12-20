import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ProfileTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)/'.build'
        self.core = self.folder/'core'
        self.core.mkdir(parents=True)
        for name in ('src','locales'):
            shutil.copytree(ROOT/name,self.core/name)
        shutil.copy2(ROOT/'deskbridge',self.core/'deskbridge')
        self.brand = self.folder/'brand'
        shutil.copytree(ROOT/'brands/default', self.brand)
        self.config = json.loads((self.brand/'brand.json').read_text())
        self.out = self.folder/'out'

    def prepare(self, **changes):
        (self.brand/'brand.json').write_text(json.dumps(self.config | changes))
        return subprocess.run([self.core/'deskbridge','prepare','--brand',self.brand,'--out',self.out],
                              capture_output=True, text=True)

    def test_isolation(self):
        run = self.prepare(name='Harbor', stem='Harbor', vendor='Example', namespace='test.example',
                           language='ru', server='https://relay.example.org')
        self.assertEqual(run.returncode, 0, run.stderr)
        info = plistlib.loads((self.out/'client/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleIdentifier'],'test.example.harbor-agent')
        self.assertEqual(info['CFBundleDisplayName'],'Harbor')
        wire = (self.out/'client-windows/BrowserWire.cs').read_text()
        identity = json.loads((self.out/'browser-extension/identity.json').read_text())
        self.assertIn(identity['extensionId'],wire)
        self.assertIn(identity['nativeHost'],wire)
        self.assertIn('Подключить', (self.out/'client-windows/Program.cs').read_text())
        self.assertIn('https://relay.example.org/v1/activate',(self.out/'client/Sources/Enrollment.swift').read_text())
        self.assertIn('https://relay.example.org/updates/windows/',(self.out/'client-windows/WindowsRelease.cs').read_text())
        self.assertEqual((self.out/'client-windows/Harbor.ico').read_bytes(),(self.brand/'windows.ico').read_bytes())
        self.assertNotEqual(self.prepare().returncode,0)

    def test_reject(self):
        for invalid in [dict(language='es'),dict(server='http://example.org'),dict(stem='../test'),
                        dict(name='bad"'),dict(private_key='no'),dict(extension_key='bad')]:
            self.assertNotEqual(self.prepare(**invalid).returncode,0)
            self.assertFalse(self.out.exists())

    def test_english(self):
        run = self.prepare()
        self.assertEqual(run.returncode,0,run.stderr)
        self.assertTrue((self.out/".build").is_dir())
        self.assertIn('Connect browser', (self.out/'client-windows/Program.cs').read_text())
        self.assertIn('Check for updates', (self.out/'client/Sources/Updates.swift').read_text())
        for folder in ['client','client-windows','browser-extension']:
            for f in (self.out/folder).rglob('*'):
                if f.suffix in {'.swift','.cs','.js','.json','.html','.plist'}:
                    self.assertNotRegex(f.read_text(),r'[а-яА-Я]|@@[a-z_]+@@',str(f))
