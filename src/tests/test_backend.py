import asyncio
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from aiohttp.test_utils import TestClient, TestServer

spec = importlib.util.spec_from_file_location('backend', Path(__file__).parents[1]/'server/backend.py')
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

class BackendTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.b = mod.Backend(self.temp.name)
        self.c = TestClient(TestServer(self.b.routes()))
        await self.c.start_server()
        self.admin = {'X-Agent-Token': self.b.admin}
        r = await self.c.post('/v1/devices', json={'name': 'test'}, headers=self.admin)
        info = await r.json()
        self.device = info['device_id']
        self.auth = {'X-Agent-Token': info['token']}

    async def asyncTearDown(self):
        await self.c.close()
        self.temp.cleanup()

    async def submit(self, id='test-1', payload=None):
        return await self.c.post('/v1/jobs', headers=self.admin, json={'id': id, 'device': self.device, 'payload': payload or {'op': 'info'}})

    async def test_disconnect_during_wake_keeps_persisted_command(self):
        class ClosingSocket:
            closed = False
            async def send_json(self, message):
                raise mod.ClientConnectionError("closing transport")
        self.b.sockets[self.device] = ClosingSocket()
        response = await self.submit('disconnect-race')
        self.assertEqual(response.status, 202)
        self.assertNotIn(self.device, self.b.sockets)
        messages = self.b.pending(self.device)
        self.assertEqual([m['id'] for m in messages], ['disconnect-race'])
        self.assertEqual(messages[0]['payload']['op'], 'info')

    async def test_automation_jobs_preserve_request_id_and_device_boundary(self):
        for op in ('computer_observe', 'computer_cua_observe', 'computer_run_steps'):
            payload = {'op': op, 'session': 'owned', 'steps': [{'action': 'inspect'}]}
            first = await self.submit(op, payload)
            self.assertEqual(first.status, 202)
            self.assertEqual((await self.submit(op, payload)).status, 202)
            record = await (await self.c.get('/v1/jobs/'+op, headers=self.admin)).json()
            self.assertEqual(record['device'], self.device)
            self.assertEqual(record['payload'], payload)
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM jobs').fetchone()[0], 3)

    async def test_retired_human_remote_cannot_issue_access(self):
        for path in ('/remote/', '/remote/status', '/remote/socket'):
            self.assertEqual((await self.c.get(path)).status, 404)
        response = await self.c.post('/v1/remote/login-invitations', headers=self.admin, json={'operator':'fixture','devices':[self.device]})
        self.assertEqual(response.status, 404)

    async def test_auth_boundaries(self):
        self.assertEqual((await self.c.get('/v1/devices')).status, 401)
        self.assertEqual((await self.c.get('/v1/devices', headers=self.auth)).status, 401)
        self.assertEqual((await self.c.get(f'/v1/devices/{self.device}/poll', headers=self.admin)).status, 401)
        self.assertEqual((await self.c.get('/health')).status, 200)

    async def test_request_id_deduplicated_and_conflicts(self):
        self.assertEqual((await self.submit()).status, 202)
        self.assertEqual((await self.submit()).status, 202)
        self.assertEqual((await self.submit(payload={'op': 'exec', 'argv': ['/bin/echo','different']})).status, 409)
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM jobs').fetchone()[0], 1)

    async def test_poll_delivery_result_and_terminal_state(self):
        await self.submit()
        r = await self.c.get(f'/v1/devices/{self.device}/poll', headers=self.auth)
        messages = (await r.json())['messages']
        self.assertEqual(messages[0]['id'], 'test-1')
        for result in [{'answer':42}, {'answer':99}]:
            r = await self.c.post(f'/v1/devices/{self.device}/results', headers=self.auth, json={'type':'result','id':'test-1','state':'completed','result':result})
            self.assertEqual(r.status, 200)
        job = await (await self.c.get('/v1/jobs/test-1', headers=self.admin)).json()
        self.assertEqual(job['result'], {'answer':42})
        self.assertFalse(self.b.pending(self.device))

    async def test_bad_job_lifetime_is_rejected_before_queueing(self):
        for ttl in ('NaN', 'infinity', 'bad', None, True):
            with self.subTest(ttl=ttl):
                response = await self.c.post('/v1/jobs', headers=self.admin, json={
                    'device': self.device, 'payload': {'op': 'info'}, 'ttl': ttl})
                self.assertEqual(response.status, 400)
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM jobs').fetchone()[0], 0)

    async def test_status_expires_only_undelivered_jobs_without_device_poll(self):
        for key in ('late', 'sent', 'waiting', 'missing-deadline'):
            await self.submit(key)
        with self.b.db:
            self.b.db.execute("UPDATE jobs SET expires=NULL WHERE id='missing-deadline'")
            self.b.db.execute("UPDATE jobs SET expires=0 WHERE id IN ('late','sent')")
            self.b.db.execute("UPDATE jobs SET state='dispatched' WHERE id='sent'")
        for key, expected in [('missing-deadline', 'expired'), ('late', 'expired'),
                              ('sent', 'dispatched'), ('waiting', 'queued')]:
            response = await self.c.get('/v1/jobs/' + key, headers=self.admin)
            self.assertEqual((await response.json())['state'], expected)
        self.assertCountEqual([j['id'] for j in self.b.pending(self.device)], ['sent', 'waiting'])

    async def test_expiry_does_not_erase_dispatched_job(self):
        await self.submit('queued'); await self.submit('dispatched')
        self.b.db.execute("UPDATE jobs SET expires=0,state='dispatched' WHERE id='dispatched'")
        self.b.db.execute("UPDATE jobs SET expires=0 WHERE id='queued'")
        self.b.db.commit()
        self.assertEqual([m['id'] for m in self.b.pending(self.device)], ['dispatched'])
        self.assertEqual(self.b.db.execute("SELECT state FROM jobs WHERE id='queued'").fetchone()[0], 'expired')

    async def test_revoke_stops_polling(self):
        await self.c.delete(f'/v1/devices/{self.device}', headers=self.admin)
        self.assertEqual((await self.c.get(f'/v1/devices/{self.device}/poll', headers=self.auth)).status, 401)
        self.assertEqual((await self.submit()).status, 404)

    async def test_unknown_and_invalid_results_rejected(self):
        r = await self.c.post(f'/v1/devices/{self.device}/results', headers=self.auth, json={'type':'result','id':'missing','state':'completed'})
        self.assertEqual(r.status, 404)
        await self.submit()
        r = await self.c.post(f'/v1/devices/{self.device}/results', headers=self.auth, json={'type':'result','id':'test-1','state':'pretend'})
        self.assertEqual(r.status, 400)

    async def test_websocket_stream_routes_and_revocation(self):
        device = await self.c.ws_connect(f'/v1/devices/{self.device}/ws', headers=self.auth)
        self.assertEqual((await device.receive_json())['type'], 'hello')
        operator = await self.c.ws_connect(f'/v1/devices/{self.device}/stream?kind=tcp&port=12345', headers=self.admin)
        opened = await device.receive_json()
        sid = opened['stream']
        await device.send_json({'type':'stream_opened','stream':sid})
        self.assertEqual((await operator.receive_json())['type'], 'stream_opened')
        await operator.send_json({'type':'stream_data','data':'aGk='})
        self.assertEqual((await device.receive_json())['data'], 'aGk=')
        await device.send_json({'type':'stream_data','stream':sid,'data':'b2s='})
        self.assertEqual((await operator.receive_json())['data'], 'b2s=')
        await self.c.delete(f'/v1/devices/{self.device}', headers=self.admin)
        await asyncio.wait_for(device.receive(), 2)
        await device.close(); await operator.close()

    async def test_binary_websocket_results_from_native_urlsession(self):
        await self.submit()
        device = await self.c.ws_connect(f'/v1/devices/{self.device}/ws', headers=self.auth)
        self.assertEqual((await device.receive_json())['type'], 'hello')
        self.assertEqual((await device.receive_json())['type'], 'command')
        await device.send_bytes(json.dumps({'type':'result','id':'test-1','state':'completed','result':{'binary':True}}).encode())
        self.assertEqual((await device.receive_json())['type'], 'ack')
        job = await (await self.c.get('/v1/jobs/test-1', headers=self.admin)).json()
        self.assertEqual(job['result'], {'binary':True})
        await device.close()

    async def test_computer_use_uses_authenticated_device_queue(self):
        payload = {'op':'computer_start','reason':'GUI-only fixture','alternatives_checked':True}
        response = await self.submit('desktop-session', payload)
        self.assertEqual(response.status, 202)
        pending = self.b.pending(self.device)
        self.assertEqual(pending[0]['payload'], payload)
        unauth = await self.c.post('/v1/jobs', json={'device':self.device,'payload':payload})
        self.assertEqual(unauth.status, 401)

    async def test_local_browser_operations_use_same_authenticated_journal_queue(self):
        operations = ('browser_local_status', 'browser_local_setup', 'browser_goal',
                      'browser_extension_status', 'browser_extension_goal',
                      'browser_extension_start', 'browser_extension_command', 'browser_extension_end')
        for op in operations:
            payload = {'op': op, 'fixture': True}
            response = await self.submit('local-' + op, payload)
            self.assertEqual(response.status, 202)
            duplicate = await self.submit('local-' + op, payload)
            self.assertEqual(duplicate.status, 202)
            unauth = await self.c.post('/v1/jobs', json={'device': self.device, 'payload': payload})
            self.assertEqual(unauth.status, 401)
        self.assertEqual(len(self.b.pending(self.device)), len(operations))

    async def test_thinking_lease_is_delivered_in_same_gui_session(self):
        # Client/CLI already support think: the relay must not reject the lease
        # and make an outer controller tear down an otherwise valid GUI task.
        payload = {'op': 'computer_think', 'session': 'existing-session', 'seconds': 600}
        response = await self.submit('thinking-lease', payload)
        self.assertEqual(response.status, 202)
        pending = self.b.pending(self.device)
        self.assertEqual(pending[0]['payload'], payload)
        await self.c.post(f'/v1/devices/{self.device}/results', headers=self.auth,
                          json={'type': 'result', 'id': 'thinking-lease', 'state': 'completed',
                                'result': {'session': 'existing-session', 'activity': 'думаю'}})
        job = await (await self.c.get('/v1/jobs/thinking-lease', headers=self.admin)).json()
        self.assertEqual(job['result']['session'], 'existing-session')
        self.assertEqual(self.b.db.execute("SELECT count(*) FROM jobs WHERE json_extract(payload, '$.op') IN ('computer_start','computer_stop')").fetchone()[0], 0)

    async def test_stream_requires_device_connection(self):
        r = await self.c.get(f'/v1/devices/{self.device}/stream?kind=tcp&port=12345', headers=self.admin)
        self.assertEqual(r.status, 409)

if __name__ == '__main__': unittest.main()
