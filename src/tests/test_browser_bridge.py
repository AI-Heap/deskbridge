import asyncio
import importlib.util
import json
import secrets
import tempfile
import time
import unittest
import uuid
from unittest.mock import patch
from pathlib import Path
from aiohttp import web, WSMsgType
from aiohttp.test_utils import TestClient, TestServer

spec = importlib.util.spec_from_file_location('bridge_backend', Path(__file__).parents[1]/'server/backend.py')
module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
ORIGIN = 'chrome-extension://kcdjddhmeafeomebliikmbpblkmkfoig'
PROTOCOL = 'openclaw-extension-relay.v2'

class BrowserBridgeTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.key = bytes(range(32))
        self.backend = module.Backend(self.temp.name, browser_key_provider=lambda:self.key)
        self.client = TestClient(TestServer(self.backend.routes())); await self.client.start_server()
        self.admin = {'X-Agent-Token': self.backend.admin}
        device = await (await self.client.post('/v1/devices', headers=self.admin, json={'name':'fixture'})).json()
        self.device = device['device_id']; self.auth = {'X-Agent-Token':device['token']}
        self.received = []; self.connections = []
        app = web.Application(); app.router.add_get('/extension', self.relay)
        self.upstream = TestServer(app); await self.upstream.start_server()
        self.port = self.upstream.port
        self.base = f'/v1/devices/{self.device}/browser-bridge'
        result = await self.client.put(f'/v1/devices/{self.device}/browser-route', headers=self.admin, json={'local_port':18799,'relay_port':self.port})
        self.assertEqual(result.status,200)
        self.epoch = uuid.uuid4().hex; self.identity = uuid.uuid4().hex
        self.server_epoch = None; self.ack = 0

    async def asyncTearDown(self):
        await self.client.close(); await self.upstream.close(); self.temp.cleanup()

    async def relay(self, req):
        from browser_auth import encode, key_id, proof
        self.assertEqual(req.headers['Origin'], ORIGIN)
        ws = web.WebSocketResponse(protocols=(PROTOCOL,)); await ws.prepare(req)
        self.connections.append(ws); fields=None
        async for frame in ws:
            if frame.type == WSMsgType.TEXT:
                self.received.append(frame.data)
                data = json.loads(frame.data)
                if data.get('type') == 'auth.hello':
                    now=int(time.time()*1000)
                    fields=dict(keyId=key_id(self.key),instanceId=encode(secrets.token_bytes(16)),sessionId=encode(secrets.token_bytes(16)),
                        clientNonce=data['clientNonce'],serverNonce=encode(secrets.token_bytes(32)),issuedAtMs=now,expiresAtMs=now+15000,
                        role='extension',transport='websocket',method='GET',resource='/extension',flow='extension')
                    await ws.send_json(dict(type='auth.challenge',v=2,**fields,serverProof=proof(self.key,'server',fields)))
                elif data.get('type') == 'auth.response':
                    self.assertEqual(data['clientProof'],proof(self.key,'client',fields))
                    await ws.send_json(dict(type='auth.ok',v=2,sessionId=fields['sessionId'],acceptProof=proof(self.key,'accept',fields,data['clientProof'])))
                elif data.get('type')=='hello':await ws.send_json({'type':'fixture.ready'})
                elif data.get('type')=='result':await ws.send_json({'type':'fixture.echo'})
        return ws

    def event(self, seq, operation, **extra):
        return {'seq':seq,'op':operation,'connection':self.identity,**extra}

    def payload(self, events=()):
        result = {'client_epoch':self.epoch,'down_ack':self.ack,'events':list(events)}
        if self.server_epoch: result['server_epoch'] = self.server_epoch
        return result

    async def exchange(self, events=()):
        r = await self.client.post(self.base, headers=self.auth, json=self.payload(events))
        self.assertEqual(r.status,200,await r.text()); body = await r.json()
        self.server_epoch = body['server_epoch']; return body

    async def ready(self):
        opened = [self.event(1,'open',port=18799,origin=ORIGIN),self.event(2,'text',text='{"type":"hello","tabs":[]}')]
        first = await self.exchange(opened)
        self.assertEqual(first['up_ack'],2)
        self.assertEqual(json.loads(first['events'][0]['text'])['type'],'fixture.ready')
        return opened, first

    async def test_status_protocol_metadata_excludes_content_and_credentials(self):
        await self.ready()
        hub = self.backend.browser_hubs[self.device]
        hub.note('relay_received', {'type':'cdp','seq':77,'method':'Runtime.evaluate',
                                  'params':{'expression':'private-page-text'},'token':'private-token'})
        hub.note('extension_received', {'type':'result','seq':77,'result':{'url':'private-url'}})
        result = await (await self.client.get(self.base+'/status',headers=self.admin)).json()
        metadata = result['diagnostics']['frames'][-2]
        self.assertIsInstance(metadata.pop('at_ms'),int)
        self.assertEqual(metadata,
                         {'stage':'relay_received','type':'cdp','seq':77,'method':'Runtime.evaluate',
                          'has_native_child_session':False})
        serialized = json.dumps(result)
        for private in ('private-page-text','private-token','private-url','expression'):
            self.assertNotIn(private, serialized)
        hub.note('extension_received',{'type':'error','seq':78,
                                      'message':'Browser action expired during uplink loss; not replayed'})
        self.assertEqual(hub.frame_trace[-1]['error_kind'],'native_delivery_expired')
        hub.note('extension_received',{'type':'error','seq':79,'message':['private-content']})
        self.assertEqual(hub.frame_trace[-1]['error_kind'],'other')
        hub.note('extension_received',{'type':'error','seq':80,
            'message':json.dumps({'code':-32001,'message':'Session with given id not found.','private':'hidden'})})
        self.assertEqual(hub.frame_trace[-1]['error_kind'],'cdp_session_not_found')
        self.assertEqual(hub.frame_trace[-1]['error_code'],-32001)
        self.assertNotIn('hidden',json.dumps(hub.diagnostics()))
        for _ in range(40):hub.note('relay_received',{'type':'cdp','seq':88})
        self.assertEqual(len(hub.diagnostics()['frames']),32)

    async def test_pending_result_can_upload_without_idle_longpoll_delay(self):
        _, first = await self.ready()
        self.ack = first['events'][-1]['seq']
        hub = self.backend.browser_hubs[self.device]
        await self.connections[0].send_json({'type':'cdp','seq':77,'method':'Runtime.enable'})
        await self.wait_for(lambda:bool(hub.pending_commands()))
        delivered = await self.exchange()
        self.ack = delivered['events'][-1]['seq']
        start = time.monotonic()
        poll = asyncio.create_task(hub.exchange(self.payload(),wait=2))
        # Native result becomes ready after it has already begun its empty poll.
        await asyncio.sleep(.01)
        await poll
        self.assertLess(time.monotonic()-start,.4)
        result = self.event(3,'text',text='{"type":"result","seq":77,"result":{}}')
        reply = await self.exchange([result])
        self.assertEqual(reply['up_ack'],3)
        await self.wait_for(lambda:not hub.pending_commands())
        self.assertTrue(hub.response_latencies)
        completed = hub.diagnostics()['completed'][-1]
        self.assertEqual(completed['method'], 'Runtime.enable')
        self.assertEqual(completed['seq'], 77)
        self.assertEqual(completed['type'], 'result')
        self.assertIsInstance(completed['elapsed_ms'], int)
        self.assertNotIn('result', completed)
        self.ack = reply['events'][-1]['seq']
        # With no pending work the transport returns to genuine long polling.
        start = time.monotonic()
        await hub.exchange(self.payload(),wait=.2)
        self.assertGreaterEqual(time.monotonic()-start,.18)

    async def duplex_ready(self, generation=1):
        ws = await self.client.ws_connect(self.base+'/ws?transport=duplex-v1',headers=self.auth)
        payload = self.payload([self.event(1,'open',port=18799,origin=ORIGIN),
                                self.event(2,'text',text='{"type":"hello","tabs":[]}')])
        payload['uplink_generation'] = generation
        await ws.send_json(payload)
        while True:
            result = await asyncio.wait_for(ws.receive_json(),2)
            self.assertEqual(result['transport'],'duplex-v1')
            self.server_epoch = result['server_epoch']
            if result['events']:
                self.ack=result['events'][-1]['seq']
                return ws

    async def test_duplex_streams_bidirectionally_without_ack_roundtrips(self):
        ws = await self.duplex_ready()
        hub = self.backend.browser_hubs[self.device]
        self.assertEqual(hub.diagnostics()['uplink_mode'],'duplex-v1')
        self.assertEqual(hub.diagnostics()['uplink_generation'],1)
        # Simulate 700ms return-path latency. Input is not serialized behind it.
        original = self.backend.send_browser_publication
        async def delayed(socket, result):
            await asyncio.sleep(.7)
            await original(socket,result)
        self.backend.send_browser_publication=delayed
        started=time.monotonic()
        for begin in range(3,1539,128):
            payload=self.payload([self.event(seq,'text',text=json.dumps({'type':'cdpEvent','method':'Fixture.event','ordinal':seq}))
                                  for seq in range(begin,min(begin+128,1539))])
            payload['uplink_generation']=1
            await ws.send_json(payload)
        await asyncio.wait_for(self.wait_for(lambda:hub.up_ack==1538),3)
        self.assertLess(time.monotonic()-started,3)
        await self.wait_for(lambda:sum(json.loads(x).get('type')=='cdpEvent' for x in self.received)==1536)
        ordinals=[json.loads(x)['ordinal'] for x in self.received if json.loads(x).get('type')=='cdpEvent']
        self.assertEqual(ordinals,list(range(3,1539)))
        self.assertFalse(self.connections[0].closed)
        self.assertLessEqual(hub.upload_bytes,8*1024*1024)
        # Downstream is pushed without any further native poll.
        self.backend.send_browser_publication=original
        await self.connections[0].send_json({'type':'cdp','seq':77,'method':'Page.enable'})
        seen=[]
        while 77 not in seen:
            result=await asyncio.wait_for(ws.receive_json(),3)
            seen.extend(json.loads(e['text']).get('seq') for e in result['events'] if e['op']=='text')
        await ws.close()

    async def test_duplex_fallback_fences_old_generation_and_recovers_lost_ack(self):
        ws=await self.duplex_ready()
        hub=self.backend.browser_hubs[self.device]
        old=hub.uplink
        event=self.event(3,'text',text='{"type":"cdpEvent","method":"Fixture.once"}')
        data={**self.payload([event]),'uplink_generation':1}
        await ws.send_json(data)
        await self.wait_for(lambda:hub.up_ack==3)
        # Do not receive the ACK; switch to HTTPS with the next transport generation.
        response=await self.client.post(self.base,headers=self.auth,json={**self.payload([event]),'uplink_generation':2})
        self.assertEqual(response.status,200)
        self.assertEqual((await response.json())['up_ack'],3)
        self.assertTrue(old.retired.is_set())
        stale={**self.payload([self.event(4,'text',text='{"type":"cdpEvent","method":"Fixture.stale"}')]),'uplink_generation':1}
        response=await self.client.post(self.base,headers=self.auth,json=stale)
        self.assertEqual(response.status,400)
        self.assertEqual(hub.up_ack,3)
        await self.wait_for(lambda:any('Fixture.once' in x for x in self.received))
        self.assertEqual(sum('Fixture.once' in x for x in self.received),1)
        self.assertFalse(any('Fixture.stale' in x for x in self.received))
        self.assertEqual(len(self.connections),1)
        await ws.close()

    async def test_streaming_sink_backpressure_and_close_wake_waiters(self):
        await self.ready()
        hub=self.backend.browser_hubs[self.device];channel=hub.channels[self.identity]
        # Occupy the shared byte credit, release it as a real writer would.
        with patch('browser_bridge.MAX_BYTES',100):
            hub.upload_bytes=95
            blocked=asyncio.create_task(channel.enqueue('{"type":"fixture"}'))
            await asyncio.sleep(.03)
            self.assertFalse(blocked.done())
            hub.upload_bytes=0;hub.capacity.set()
            await asyncio.wait_for(blocked,.3)
            await self.wait_for(lambda:hub.upload_bytes==0)
            hub.upload_bytes=95
            blocked=asyncio.create_task(channel.enqueue('{"type":"fixture"}'))
            await asyncio.sleep(.03)
            await channel.close()
            with self.assertRaisesRegex(ValueError,'closed|retired'):
                await asyncio.wait_for(blocked,.3)
            hub.upload_bytes=0

    async def test_duplex_reconnect_is_idle_and_replays_only_unacked_downstream(self):
        ws=await self.duplex_ready()
        hub=self.backend.browser_hubs[self.device]
        await ws.send_json({**self.payload(),'uplink_generation':1})
        await asyncio.wait_for(ws.receive_json(),1)
        await ws.close()
        ws=await self.client.ws_connect(self.base+'/ws?transport=duplex-v1',headers=self.auth)
        await ws.send_json({**self.payload(),'uplink_generation':2})
        reply=await asyncio.wait_for(ws.receive_json(),1)
        self.assertEqual(reply['events'],[])
        # Already acknowledged nonzero down_seq must not cause empty TX spinning.
        with self.assertRaises(asyncio.TimeoutError):
            await asyncio.wait_for(ws.receive_json(),.1)
        for seq in range(300):
            frame={'type':'cdp','seq':seq,'method':'Page.enable'}
            hub.push(self.identity,json.dumps(frame),time.time()+10,frame)
        delivered=[]
        while len(delivered)<300:
            result=await asyncio.wait_for(ws.receive_json(),1)
            delivered.extend(result['events'])
        self.assertEqual([e['seq'] for e in delivered],list(range(2,302)))
        self.assertEqual(len(hub.down),300)
        await ws.close()
        ws=await self.client.ws_connect(self.base+'/ws?transport=duplex-v1',headers=self.auth)
        await ws.send_json({**self.payload(),'uplink_generation':3})
        replay=[]
        while len(replay)<300:
            replay.extend((await asyncio.wait_for(ws.receive_json(),1))['events'])
        self.assertEqual(replay,delivered)
        self.ack=301
        await ws.send_json({**self.payload(),'uplink_generation':3})
        await self.wait_for(lambda:not hub.down)
        await ws.close()

    async def test_streaming_full_128_sink_applies_backpressure_without_dropping(self):
        await self.ready()
        hub=self.backend.browser_hubs[self.device];channel=hub.channels[self.identity]
        release=asyncio.Event();original=channel.ws.send_str
        async def slow(text):
            await release.wait()
            await original(text)
        channel.ws.send_str=slow
        frames=[self.event(seq,'text',text=json.dumps({'type':'cdpEvent','method':'Fixture.flow','ordinal':seq}))
                for seq in range(3,259)]
        await hub.receive(self.payload(frames[:128]))
        second=asyncio.create_task(hub.receive(self.payload(frames[128:])))
        await asyncio.sleep(.03)
        self.assertFalse(second.done())
        self.assertLessEqual(channel.input.qsize(),128)
        self.assertFalse(channel.closing)
        release.set()
        await asyncio.wait_for(second,1)
        await self.wait_for(lambda:sum('Fixture.flow' in x for x in self.received)==256)
        self.assertEqual(hub.up_ack,258)
        self.assertEqual([json.loads(x)['ordinal'] for x in self.received if 'Fixture.flow' in x],list(range(3,259)))

    async def test_sink_deadline_remains_bounded_despite_unusable_capacity_wakes(self):
        await self.ready()
        hub=self.backend.browser_hubs[self.device];channel=hub.channels[self.identity]
        with patch('browser_bridge.MAX_BYTES',100), patch('browser_bridge.CAPACITY_WAIT',.05):
            hub.upload_bytes=95
            async def spuriously_wake():
                while not channel.closing:
                    hub.capacity.set()
                    await asyncio.sleep(0)
            wake=asyncio.create_task(spuriously_wake())
            started=time.monotonic()
            try:
                with self.assertRaisesRegex(ValueError,'backpressure timeout'):
                    await asyncio.wait_for(channel.enqueue('{"type":"fixture"}'),.3)
                self.assertLess(time.monotonic()-started,.3)
                self.assertTrue(channel.closing)
            finally:
                wake.cancel();await asyncio.gather(wake,return_exceptions=True)
                hub.upload_bytes=0

    async def test_invalid_duplex_frame_cancels_blocked_publisher_before_closing(self):
        ws=await self.duplex_ready()
        publishing=asyncio.Event();cancelled=asyncio.Event()
        async def blocked(socket,result):
            publishing.set()
            try:await asyncio.Event().wait()
            finally:cancelled.set()
        self.backend.send_browser_publication=blocked
        await ws.send_json({**self.payload(),'uplink_generation':1})
        await asyncio.wait_for(publishing.wait(),1)
        await ws.send_json({**self.payload([self.event(4,'text',text='{}')]),'uplink_generation':1})
        frame=await asyncio.wait_for(ws.receive(),1)
        self.assertEqual(frame.type,WSMsgType.CLOSE)
        self.assertEqual(frame.data,4003)
        self.assertTrue(cancelled.is_set())
        await ws.close()

    async def test_pending_lease_rejection_and_close_do_not_leave_hot_polling(self):
        _, first = await self.ready()
        hub = self.backend.browser_hubs[self.device]
        channel = hub.channels[self.identity]
        channel.pending[7] = {'deadline':0,'started':0,'type':'detach','seq':7}
        self.assertEqual(hub.pending_commands(),[])
        channel.pending[8] = {'deadline':time.monotonic()+20,'started':time.monotonic(),'type':'detach','seq':8}
        await channel.reject({'seq':8})
        self.assertEqual(hub.pending_commands(),[])
        channel.pending[9] = {'deadline':time.monotonic()+20,'started':time.monotonic(),'type':'detach','seq':9}
        await channel.close()
        self.assertEqual(channel.pending,{})

    async def wait_for(self, predicate):
        for _ in range(100):
            if predicate(): return
            await asyncio.sleep(.01)
        self.fail('Fixture event did not arrive')

    async def test_wss_drop_to_https_keeps_same_upstream_and_deduplicates(self):
        ws = await self.client.ws_connect(self.base+'/ws',headers=self.auth)
        events=[self.event(1,'open',port=18799,origin=ORIGIN),self.event(2,'text',text='{"type":"hello","tabs":[]}')]
        await ws.send_json(self.payload(events)); result=await ws.receive_json()
        self.server_epoch=result['server_epoch']; self.assertEqual(result['up_ack'],2)
        await ws.close()
        duplicate=await self.exchange(events) # simulate lost acknowledgement
        self.assertEqual(duplicate['events'],result['events'])
        self.assertEqual(len(self.connections),1)
        self.assertFalse(self.connections[0].closed)
        self.assertEqual(sum(json.loads(x).get('type')=='hello' for x in self.received),1)
        self.ack=result['events'][-1]['seq']
        response=await self.exchange([self.event(3,'text',text='{"type":"result","seq":99}')])
        self.assertEqual(response['up_ack'],3)
        self.assertEqual(json.loads(response['events'][0]['text'])['type'],'fixture.echo')
        # Relay heartbeat is answered while there is no agent uplink request.
        await self.connections[0].send_json({'type':'ping'})
        await self.wait_for(lambda:any(json.loads(x).get('type')=='pong' for x in self.received))
        self.assertFalse(self.connections[0].closed)
        again=await self.client.ws_connect(self.base+'/ws',headers=self.auth)
        self.ack=response['events'][-1]['seq']
        await again.send_json(self.payload()); restored=await again.receive_json()
        self.assertEqual(restored['server_epoch'],self.server_epoch)
        self.assertEqual(len(self.connections),1)
        await again.close()

    async def test_expired_real_cdp_action_is_rejected_not_replayed(self):
        _,first=await self.ready(); self.ack=first['events'][-1]['seq']
        hub=self.backend.browser_hubs[self.device]
        await self.connections[0].send_json({'type':'cdp','seq':42,'method':'Input.dispatchMouseEvent','params':{}})
        await self.wait_for(lambda:any(e.get('_parsed',{}).get('seq')==42 for e in hub.down))
        for event in hub.down:
            if (event.get('_parsed') or {}).get('seq')==42:event['expires']=0
        result=await self.exchange()
        self.assertEqual(result['events'][0]['op'],'skip')
        await self.wait_for(lambda:any(json.loads(x).get('seq')==42 for x in self.received))
        await self.exchange() # unacked skipped frame can repeat, action cannot
        errors=[json.loads(x) for x in self.received if json.loads(x).get('seq')==42]
        self.assertEqual(len(errors),1); self.assertEqual(errors[0]['type'],'error')

    async def test_cold_setup_has_bounded_deadline_but_input_and_unknown_stay_short(self):
        _, first = await self.ready(); self.ack = first['events'][-1]['seq']
        hub = self.backend.browser_hubs[self.device]
        commands = [
            {'type':'cdp','method':'Target.setAutoAttach'},
            {'type':'detach'},
            {'type':'cdp','method':'Input.dispatchMouseEvent'},
            {'type':'cdp','method':'Runtime.evaluate'},
            {'type':'cdp','method':'Page.addScriptToEvaluateOnNewDocument'},
            {'type':'cdp','method':'Unknown.futureMethod'},
        ]
        for seq, command in enumerate(commands, 100):
            await self.connections[0].send_json({**command, 'seq':seq})
        await self.wait_for(lambda:len(hub.pending_commands()) == len(commands))
        now = time.time()
        for event in hub.down:
            seq = (event.get('_parsed') or {}).get('seq')
            if seq is not None:
                remaining = event['expires'] - now
                self.assertGreater(remaining, 9 if seq < 102 else 1)
                self.assertLessEqual(remaining, 10 if seq < 102 else 2)
                # Simulate a 3-second cold-start batch queue in production exchange.
                event['expires'] -= 3
        delivered = await self.exchange()
        self.assertEqual([e['op'] for e in delivered['events']],
                         ['text','text','skip','skip','skip','skip'])

    async def test_cold_multi_tab_batch_keeps_order_and_ack_without_extra_roundtrips(self):
        _, first = await self.ready(); self.ack = first['events'][-1]['seq']
        hub = self.backend.browser_hubs[self.device]
        for seq in range(100, 200):
            await self.connections[0].send_json({'type':'cdp','seq':seq,'method':'Page.enable'})
        await self.wait_for(lambda:len(hub.pending_commands()) == 100)
        delivered = await self.exchange()
        self.assertEqual([json.loads(e['text'])['seq'] for e in delivered['events']], list(range(100,200)))
        # Lost acknowledgement returns identical delivery sequence, not new commands.
        duplicate = await self.exchange()
        self.assertEqual(duplicate['events'],delivered['events'])
        self.ack = delivered['events'][-1]['seq']
        self.assertEqual((await self.exchange())['events'],[])

    async def test_download_batch_byte_budget_preserves_progress_or_closes_oversize(self):
        _, first = await self.ready(); self.ack = first['events'][-1]['seq']
        hub = self.backend.browser_hubs[self.device]
        for seq in (100,101):
            frame = {'type':'cdp','seq':seq,'method':'Fixture.read','padding':'x'*700}
            hub.push(self.identity,json.dumps(frame),time.time()+10,frame)
        with patch('browser_bridge.MAX_BATCH_BYTES',2200):
            first = await self.exchange()
            self.assertEqual(len(first['events']),1)
            self.assertLess(len(json.dumps(first).encode()),2200)
            self.ack = first['events'][-1]['seq']
            second = await self.exchange()
            self.assertEqual(json.loads(second['events'][0]['text'])['seq'],101)
            self.ack = second['events'][-1]['seq']
            oversized = {'type':'cdp','seq':102,'padding':'x'*2000}
            hub.push(self.identity,json.dumps(oversized),time.time()+10,oversized)
            failed = await self.exchange()
            self.assertEqual(failed['events'][0]['op'],'skip')
            self.assertLess(len(json.dumps(failed).encode()),2200)
            await self.wait_for(lambda:self.identity not in hub.channels)

    async def test_offline_action_refuses_immediately_without_queueing(self):
        await self.ready();hub=self.backend.browser_hubs[self.device];hub.last_contact=0
        await self.connections[0].send_json({'type':'closeTab','seq':55,'tabId':1})
        await self.wait_for(lambda:any(json.loads(x).get('seq')==55 for x in self.received))
        self.assertFalse(any((x.get('_parsed') or {}).get('seq')==55 for x in hub.down))

    async def test_auth_routes_sequences_and_device_isolation(self):
        self.assertEqual((await self.client.post(self.base,json=self.payload())).status,401)
        bad=[self.event(1,'open',port=19000,origin=ORIGIN)]
        self.assertEqual((await self.client.post(self.base,headers=self.auth,json=self.payload(bad))).status,400)
        gap=[self.event(2,'open',port=18799,origin=ORIGIN)]
        self.assertEqual((await self.client.post(self.base,headers=self.auth,json=self.payload(gap))).status,400)
        bad=[self.event(1,'open',port=18799,origin='https://attacker.invalid')]
        self.assertEqual((await self.client.post(self.base,headers=self.auth,json=self.payload(bad))).status,400)
        self.assertEqual(len(self.connections),0)
        self.assertEqual((await self.client.put(f'/v1/devices/{self.device}/browser-route',headers=self.auth,json={'local_port':18799,'relay_port':1234})).status,401)

    async def test_restart_epoch_closes_old_logical_session_no_replay(self):
        await self.ready();old=self.backend.browser_hubs.pop(self.device);await old.close()
        result=await self.exchange([self.event(3,'text',text='{"type":"result","seq":7}')])
        self.assertTrue(result['reset']);self.assertEqual(result['events'],[])
        self.assertEqual(len(self.connections),1)

    async def test_multiple_browser_ports_are_isolated(self):
        app=web.Application();app.router.add_get('/extension',self.relay)
        second=TestServer(app);await second.start_server()
        try:
            response=await self.client.put(f'/v1/devices/{self.device}/browser-route',headers=self.admin,json={'local_port':18801,'relay_port':second.port})
            self.assertEqual(response.status,200)
            another=uuid.uuid4().hex
            events=[self.event(1,'open',port=18799,origin=ORIGIN),
                    {'seq':2,'op':'open','connection':another,'port':18801,'origin':ORIGIN},
                    self.event(3,'text',text='{"type":"hello","tabs":[]}'),
                    {'seq':4,'op':'text','connection':another,'text':'{"type":"hello","tabs":[]}'}]
            result=await self.exchange(events)
            await self.wait_for(lambda:len(self.connections)==2)
            if len(result['events'])<2:result=await self.exchange()
            self.assertEqual({e['connection'] for e in result['events']},{self.identity,another})
            self.assertEqual(sum(json.loads(x).get('type')=='auth.hello' for x in self.received),2)
        finally:await second.close()

    async def test_client_epoch_retirement_and_revoke(self):
        await self.ready();old=self.epoch;self.epoch=uuid.uuid4().hex;self.ack=0
        await self.exchange()
        body=self.payload();body['client_epoch']=old
        self.assertEqual((await self.client.post(self.base,headers=self.auth,json=body)).status,400)
        await self.client.delete(f'/v1/devices/{self.device}',headers=self.admin)
        self.assertEqual((await self.client.post(self.base,headers=self.auth,json=self.payload())).status,401)
        self.assertTrue(self.connections[0].closed)

if __name__=='__main__':unittest.main()
