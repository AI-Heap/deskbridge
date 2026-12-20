import base64
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from update_release import BASE, verify
from update_publish_server import publish


class UpdatesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.root = Path(cls.temp.name)
        cls.key = cls.root / 'key.pem'; cls.public = cls.root / 'public.pem'
        subprocess.run(['openssl', 'genpkey', '-algorithm', 'RSA', '-pkeyopt', 'rsa_keygen_bits:2048',
                        '-out', str(cls.key)], check=True, capture_output=True)
        cls.public.write_bytes(subprocess.check_output(['openssl', 'pkey', '-in', str(cls.key), '-pubout']))

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def release(self, build=32, body=b'fixture package', windows=False):
        value = dict(version='0.8.19', build=build, minimum_macos=13,
                     size=len(body), sha256=hashlib.sha256(body).hexdigest(),
                     url=BASE + f'@@stem@@Agent-0.8.19-{build}.pkg')
        if windows:
            value.pop('minimum_macos')
            value.update(platform='windows-x64', version='0.1.0-preview.5', minimum_windows_build=17763, url=BASE + f'windows/@@stem@@Agent-0.1.0-preview.5-{build}-Setup.exe')
        payload = json.dumps(value).encode()
        signature = subprocess.check_output(['openssl', 'dgst', '-sha256', '-sign', str(self.key)], input=payload)
        return json.dumps(dict(payload=base64.b64encode(payload).decode(),
                               signature=base64.b64encode(signature).decode())).encode(), value

    def bundle(self, envelope, value, body=b'fixture package', extra=False):
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode='w') as archive:
            for name, data in [('latest.json', envelope), (value['url'].split('/')[-1], body)]:
                info = tarfile.TarInfo(name); info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
            if extra: archive.addfile(tarfile.TarInfo('../outside'))
        stream.seek(0)
        return stream

    def test_atomic_publish_and_idempotent_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); envelope, value = self.release()
            publish(self.bundle(envelope, value), root, self.public)
            self.assertEqual(verify((root / 'latest.json').read_bytes(), self.public), value)
            publish(self.bundle(envelope, value), root, self.public)
            self.assertEqual(len(list(root.glob('*.pkg'))), 1)

    def test_bad_signature_bytes_truncation_and_extra_keep_previous(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); previous, old = self.release()
            publish(self.bundle(previous, old), root, self.public)
            newer, value = self.release(build=33)
            forged = json.loads(newer); forged['payload'] = base64.b64encode(b'{}').decode()
            attempts = [self.bundle(json.dumps(forged).encode(), value),
                        self.bundle(newer, value, body=b'X' * value['size']),
                        self.bundle(newer, value, extra=True)]
            truncated = self.bundle(newer, value).getvalue()[:1024]
            attempts.append(io.BytesIO(truncated))
            for attempt in attempts:
                with self.assertRaises(Exception): publish(attempt, root, self.public)
                self.assertEqual((root / 'latest.json').read_bytes(), previous)
                self.assertFalse((root / value['url'].split('/')[-1]).exists())

    def test_rollback_and_same_build_replacement_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); latest, value = self.release(build=33)
            publish(self.bundle(latest, value), root, self.public)
            for envelope, candidate, body in [(*self.release(), b'fixture package'),
                                             (*self.release(build=33, body=b'changed'), b'changed')]:
                with self.assertRaises(Exception): publish(self.bundle(envelope, candidate, body), root, self.public)
            self.assertEqual((root / 'latest.json').read_bytes(), latest)

    def test_windows_channel_is_independent_and_atomic(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mac, old = self.release(build=38)
            publish(self.bundle(mac, old), root, self.public)
            win, current = self.release(build=18, windows=True)
            publish(self.bundle(win, current), root, self.public)
            self.assertEqual((root / 'latest.json').read_bytes(), mac)
            self.assertEqual(verify((root / 'windows/latest.json').read_bytes(), self.public), current)
            publish(self.bundle(win, current), root, self.public)
            for envelope, value in [self.release(build=17, windows=True), self.release(build=18, body=b'changed', windows=True)]:
                with self.assertRaises(Exception):
                    publish(self.bundle(envelope, value), root, self.public)
            self.assertEqual((root / 'windows/latest.json').read_bytes(), win)
            self.assertEqual((root / 'latest.json').read_bytes(), mac)

    def test_windows_cannot_redirect_or_cross_platform(self):
        from update_release import validate
        _, value = self.release(build=18, windows=True)
        for changes in [{'url': BASE + '@@stem@@Agent-0.1.0-preview.5-18-Setup.exe'},
                        {'platform': 'windows-arm64'}, {'minimum_windows_build': True},
                        {'url': 'https://other.example/Setup.exe'}]:
            with self.assertRaises(ValueError):
                validate(dict(value, **changes))


if __name__ == '__main__':
    unittest.main()
