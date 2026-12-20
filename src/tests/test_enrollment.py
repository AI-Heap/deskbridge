import asyncio
import importlib.util
from pathlib import Path
import tempfile
import time
import unittest
from aiohttp.test_utils import TestClient, TestServer

spec = importlib.util.spec_from_file_location('enrollment_backend', Path(__file__).parents[1]/'server/backend.py')
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

class EnrollmentTests(unittest.IsolatedAsyncioTestCase):
    async def open_backend(self):
        self.b = mod.Backend(self.temp.name, {'endpoints':['https://agent.example.invalid'], 'basic_user':'fixture', 'basic_password':'not-a-real-secret'})
        self.c = TestClient(TestServer(self.b.routes())); await self.c.start_server()
        self.p = TestClient(TestServer(self.b.activation_routes())); await self.p.start_server()
        self.admin = {'X-Agent-Token':self.b.admin}

    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory(); await self.open_backend()
    async def asyncTearDown(self):
        await self.p.close(); await self.c.close(); self.temp.cleanup()
    async def invitation(self, name='Test person'):
        response = await self.c.post('/v1/invitations', headers=self.admin, json={'name':name})
        self.assertEqual(response.status,201); return await response.json()
    async def activate(self, code, claim='a'*64):
        return await self.p.post('/v1/activate', json={'code':code,'claim_secret':claim})

    async def test_admin_and_public_route_boundaries(self):
        self.assertEqual((await self.c.post('/v1/invitations',json={'name':'Test'})).status,401)
        for path in ['/v1/devices','/v1/jobs/x','/v1/invitations']:
            self.assertEqual((await self.p.get(path)).status,404)
        self.assertEqual((await self.p.get('/')).status,200)

    async def test_six_character_code_single_use_and_retry(self):
        invitation=await self.invitation()
        self.assertEqual(len(invitation['code']),6)
        self.assertFalse(set(invitation['code']) & set('01IO'))
        first=await self.activate(' '+invitation['code'].lower()+' ')
        self.assertEqual(first.status,200); body=await first.json()
        self.assertEqual(body['device_id'],invitation['device_id'])
        replay=await self.activate(invitation['code'])
        self.assertEqual(await replay.json(),body)
        self.assertEqual((await self.activate(invitation['code'],'b'*64)).status,409)
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM devices').fetchone()[0],1)
        self.assertEqual(first.headers['Cache-Control'],'no-store')
        stored=str([tuple(r) for r in self.b.db.execute('SELECT * FROM invitations')])
        self.assertNotIn(invitation['code'],stored); self.assertNotIn(body['token'],stored)
        self.assertNotEqual(body['token'],invitation['code'])

    async def test_expiry_and_revocation(self):
        old=await self.invitation()
        self.b.db.execute('UPDATE invitations SET expires=0 WHERE id=?',(old['invitation_id'],)); self.b.db.commit()
        self.assertEqual((await self.activate(old['code'])).status,410)
        revoked=await self.invitation()
        self.assertEqual((await self.c.delete('/v1/invitations/'+revoked['invitation_id'],headers=self.admin)).status,200)
        self.assertEqual((await self.activate(revoked['code'])).status,410)
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM devices').fetchone()[0],0)

    async def test_concurrent_claims_only_one_device(self):
        invitation=await self.invitation()
        results=await asyncio.gather(self.activate(invitation['code'],'a'*64),self.activate(invitation['code'],'b'*64))
        self.assertEqual(sorted(r.status for r in results),[200,409])
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM devices').fetchone()[0],1)

    async def test_accepted_claim_survives_restart(self):
        invitation=await self.invitation(); response=await self.activate(invitation['code']); first=await response.json()
        await self.p.close(); await self.c.close(); await self.open_backend()
        retry=await self.activate(invitation['code'])
        self.assertEqual(retry.status,200); self.assertEqual(await retry.json(),first)
        self.assertEqual((await self.activate(invitation['code'],'b'*64)).status,409)

    async def test_device_revocation_prevents_credential_recovery(self):
        invitation=await self.invitation(); await self.activate(invitation['code'])
        await self.c.delete('/v1/devices/'+invitation['device_id'],headers=self.admin)
        self.assertEqual((await self.activate(invitation['code'])).status,410)

    async def test_rate_limit_and_bad_input(self):
        self.assertEqual((await self.activate('bad')).status,400)
        self.assertEqual((await self.activate('ABCDEF','short')).status,400)
        for _ in range(18):
            self.assertEqual((await self.activate('ABCDEF')).status,410)
        self.assertEqual((await self.activate('ABCDEF')).status,429)

    async def test_activation_cannot_supply_policy_or_person_name(self):
        invitation=await self.invitation('Expected person')
        response=await self.p.post('/v1/activate',json={'code':invitation['code'],'claim_secret':'a'*64,'name':'Other','endpoints':['http://evil.invalid'],'allowed_roots':['/']})
        body=await response.json()
        self.assertEqual(body['name'],'Expected person')
        self.assertEqual(body['endpoints'],['https://agent.example.invalid'])
        self.assertNotIn('allowed_roots',body)
        row=self.b.db.execute('SELECT * FROM devices WHERE id=?',(body['device_id'],)).fetchone()
        self.assertEqual(row['token_hash'],mod.digest(body['token']))
