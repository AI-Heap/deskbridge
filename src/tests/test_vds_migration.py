import json
import shutil
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path
from aiohttp import WSServerHandshakeError
from aiohttp.test_utils import TestClient, TestServer
sys.path.insert(0,str(Path(__file__).parents[1]/'server'))
from backend import Backend

class VDSMigrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_legacy_and_human_remote_absent_own_jobs_remain(self):
        with tempfile.TemporaryDirectory() as tmp:
            b=Backend(tmp,legacy_browser_enabled=False)
            c=TestClient(TestServer(b.routes()));await c.start_server()
            try:
                admin={'X-Agent-Token':b.admin}
                d=await(await c.post('/v1/devices',headers=admin,json={'name':'fixture'})).json()
                token={'X-Agent-Token':d['token']};device=d['device_id']
                base=f'/v1/devices/{device}/browser-bridge'
                self.assertEqual((await c.post(base,headers=token,json={})).status,503)
                with self.assertRaises(WSServerHandshakeError) as error:await c.ws_connect(base+'/ws',headers=token)
                self.assertEqual(error.exception.status,503)
                self.assertEqual(b.browser_hubs,{})
                self.assertEqual((await c.get('/remote/')).status,404)
                self.assertEqual((await c.get('/remote/status?computer='+device)).status,404)
                job={'device':device,'id':'migration-own-status','payload':{'op':'browser_extension_status'}}
                self.assertEqual((await c.post('/v1/jobs',headers=admin,json=job)).status,202)
                ws=await c.ws_connect(f'/v1/devices/{device}/ws',headers=token)
                self.assertEqual((await ws.receive_json())['type'],'hello')
                command=await ws.receive_json();self.assertEqual(command['id'],job['id']);self.assertEqual(command['payload'],job['payload'])
                await ws.send_json({'type':'result','id':job['id'],'state':'completed','result':{'fixture':True}})
                self.assertEqual((await ws.receive_json())['type'],'ack');await ws.close()
            finally:await c.close()

    async def test_consistent_copy_preserves_pairing_admin_and_receipts(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);source=Backend(root/'source')
            admin=source.admin;activation=source.activation_key
            source.db.execute('INSERT INTO devices VALUES(?,?,?,0)',('fixture','Name','original-token-hash'))
            source.db.execute('INSERT INTO jobs VALUES(?,?,?,?,?,?,?)',('saved','fixture','{}',1,2,'outcome_unknown','{"not_replayed":true}'));source.db.commit()
            destination=root/'destination';destination.mkdir()
            target=sqlite3.connect(destination/'state.sqlite3');source.db.backup(target);target.close();source.db.close()
            for name in ('admin.token','activation.key'):shutil.copyfile(root/'source'/name,destination/name)
            moved=Backend(destination,legacy_browser_enabled=False)
            try:
                self.assertEqual(moved.admin,admin);self.assertEqual(moved.activation_key,activation)
                self.assertEqual(moved.db.execute('select token_hash from devices').fetchone()[0],'original-token-hash')
                self.assertEqual(moved.db.execute('select state from jobs').fetchone()[0],'outcome_unknown')
                self.assertEqual(moved.pending('fixture'),[],'unknown outcome must never be replayed after migration')
            finally:moved.db.close()
