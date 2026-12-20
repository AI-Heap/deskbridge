import asyncio
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
sys.path.insert(0,str(Path(__file__).parents[1]/'server'))
from browser_auth import read_private_relay_key,proof,key_id,encode,authenticate
from aiohttp import WSMsgType
from types import SimpleNamespace

class BrowserAuthTests(unittest.IsolatedAsyncioTestCase):
    def test_official_javascript_vectors(self):
        vector=json.loads((Path(__file__).parent/'browser_relay_auth_vector.json').read_text())
        for kind in ('server','client','accept'):
            self.assertEqual(proof(bytes.fromhex(vector['key']),kind,vector['fields'],vector['client']),vector[kind])

    def test_private_key_file_refuses_permissions_and_symlinks(self):
        with tempfile.TemporaryDirectory() as directory:
            path=Path(directory)/'relay.secret';path.write_text(bytes(range(32)).hex()+'\n');path.chmod(0o600)
            self.assertEqual(read_private_relay_key(path),bytes(range(32)))
            path.chmod(0o644)
            with self.assertRaises(ValueError):read_private_relay_key(path)
            path.chmod(0o600);link=Path(directory)/'link';link.symlink_to(path)
            with self.assertRaises(ValueError):read_private_relay_key(link)
            path.write_text('not a relay key')
            with self.assertRaises(ValueError):read_private_relay_key(path)

    async def test_invalid_upstream_proof_is_never_accepted(self):
        key=bytes(range(32))
        class Impostor:
            async def send_json(self,data):self.hello=data
            async def receive(self):
                now=int(time.time()*1000)
                fields=dict(type='auth.challenge',v=2,keyId=key_id(key),instanceId=encode(bytes(16)),sessionId=encode(bytes(16)),
                    clientNonce=self.hello['clientNonce'],serverNonce=encode(bytes(32)),issuedAtMs=now,expiresAtMs=now+15000,
                    role='extension',transport='websocket',method='GET',resource='/extension',flow='extension',serverProof=encode(bytes(32)))
                return SimpleNamespace(type=WSMsgType.TEXT,data=json.dumps(fields))
        with self.assertRaises(ValueError):await authenticate(Impostor(),key)
