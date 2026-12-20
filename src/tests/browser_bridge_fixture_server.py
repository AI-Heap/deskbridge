"""Private loopback-only fixture; never starts or controls the owner's browser."""
import argparse
import asyncio
import importlib.util
import json
import os
import secrets
import time
from pathlib import Path
import tempfile
import uuid
from aiohttp import web, WSMsgType

spec=importlib.util.spec_from_file_location('fixture_backend',Path(__file__).parents[1]/'server/backend.py')
mod=importlib.util.module_from_spec(spec);spec.loader.exec_module(mod)

class FixtureBackend(mod.Backend):
    offline=False; disable_ws=False; legacy_ws=False; publication_delay=0; require_ws=False
    def __init__(self,*a,**kw):
        self.relay_key=bytes(range(32))
        super().__init__(*a,browser_key_provider=lambda:self.relay_key,**kw)
        self.uplinks=set();self.extension=None;self.connections=0;self.received=[];self.http_exchanges=0
        self.duplex_connections=0;self.legacy_connections=0;self.burst_started=None;self.burst_elapsed=None
    async def browser_exchange(self,req):
        if self.offline or self.require_ws:raise web.HTTPServiceUnavailable()
        self.http_exchanges+=1
        return await super().browser_exchange(req)
    async def browser_ws(self,req):
        if self.offline or self.disable_ws:raise web.HTTPServiceUnavailable()
        self.require_ws=False
        device=self.authorize(req,True);hub=self.browser_hub(device)
        ws=web.WebSocketResponse(max_msg_size=mod.MAX_MESSAGE);await ws.prepare(req);self.uplinks.add(ws)
        try:
            if self.legacy_ws:
                self.legacy_connections+=1
                req=req.clone(rel_url=req.rel_url.with_query({}))
            else:self.duplex_connections+=1
            await self.serve_browser_uplink(req,ws,hub)
        except (ConnectionError, mod.ClientConnectionError):pass
        finally:self.uplinks.discard(ws)
        return ws
    async def send_browser_publication(self,ws,result):
        if self.publication_delay:await asyncio.sleep(self.publication_delay)
        await super().send_browser_publication(ws,result)
    async def control(self,req):
        if req.headers.get('X-Fixture-Token')!=self.fixture_token:raise web.HTTPUnauthorized()
        op=req.match_info['operation']
        if op in ('first-action','second-action'):
            await self.extension.send_json({'type':'cdp','seq':100 if op=='first-action' else 200,'method':'Input.dispatchMouseEvent','params':{'fixture':True}})
        elif op=='burst':
            self.publication_delay=.7;self.burst_started=time.monotonic()
            await self.extension.send_json({'type':'cdp','seq':300,'method':'Page.enable','params':{'fixtureBurst':True}})
        elif op=='end-burst':self.publication_delay=0
        elif op=='drop-wss':
            self.disable_ws=True
            for ws in list(self.uplinks):
                if ws._req.transport:ws._req.transport.abort()
        elif op in ('offline','offline-auth'):
            self.offline=True
            for ws in list(self.uplinks):
                if ws._req.transport:ws._req.transport.abort()
            async def stale():
                await asyncio.sleep(4)
                await self.extension.send_json({'type':'closeTab','seq':150,'tabId':123})
            if op=='offline':asyncio.create_task(stale())
        elif op=='online':self.offline=False
        elif op=='legacy-online':
            # A healthy HTTPS fallback is intentionally held for30s by production.
            # Refuse it in this fixture until WSS connects, so old-server coverage
            # is deterministic instead of depending on the outage recovery phase.
            self.offline=False;self.disable_ws=False;self.legacy_ws=True;self.require_ws=True
        elif op=='duplex-again':
            self.legacy_ws=False;self.require_ws=True
            for ws in list(self.uplinks):
                if ws._req.transport:ws._req.transport.abort()
        elif op!='report':raise web.HTTPNotFound()
        return web.json_response({'upstream_connections':self.connections,'auth_hellos':sum(x.get('type')=='auth.hello' for x in self.received),
            'http_exchanges':self.http_exchanges,'duplex_connections':self.duplex_connections,'legacy_connections':self.legacy_connections,
            'active_uplinks':len(self.uplinks),
            'active_mode':next(iter(self.browser_hubs.values())).diagnostics()['uplink_mode'] if self.browser_hubs else None,
            'burst_ms':self.burst_elapsed,'burst_ordinals':[x['ordinal'] for x in self.received if x.get('type')=='cdpEvent'],
            'offline_action_rejected':any(x.get('type')=='error' and x.get('seq')==150 for x in self.received)})
    async def relay(self,req):
        ws=web.WebSocketResponse(protocols=('openclaw-extension-relay.v2',));await ws.prepare(req)
        self.extension=ws;self.connections+=1
        from browser_auth import encode,key_id,proof
        fields=None
        async def ping():
            while not ws.closed:
                await asyncio.sleep(1)
                if not ws.closed:await ws.send_json({'type':'ping'})
        timer=asyncio.create_task(ping())
        try:
            async for frame in ws:
                if frame.type==WSMsgType.TEXT:
                    data=json.loads(frame.data);self.received.append(data)
                    if data.get('type')=='auth.hello':
                        now=int(time.time()*1000)
                        fields=dict(keyId=key_id(self.relay_key),instanceId=encode(secrets.token_bytes(16)),sessionId=encode(secrets.token_bytes(16)),clientNonce=data['clientNonce'],serverNonce=encode(secrets.token_bytes(32)),issuedAtMs=now,expiresAtMs=now+15000,role='extension',transport='websocket',method='GET',resource='/extension',flow='extension')
                        await ws.send_json(dict(type='auth.challenge',v=2,**fields,serverProof=proof(self.relay_key,'server',fields)))
                    elif data.get('type')=='auth.response':
                        assert data['clientProof']==proof(self.relay_key,'client',fields)
                        await ws.send_json(dict(type='auth.ok',v=2,sessionId=fields['sessionId'],acceptProof=proof(self.relay_key,'accept',fields,data['clientProof'])))
                    elif data.get('type')=='result' and data.get('seq')==300:
                        self.burst_elapsed=round((time.monotonic()-self.burst_started)*1000)
        finally:
            timer.cancel();await asyncio.gather(timer,return_exceptions=True)
        return ws

async def main():
    parser=argparse.ArgumentParser();parser.add_argument('--config-out',required=True);parser.add_argument('--listen-port',type=int,default=0);args=parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='@@lower@@-browser-test-',dir=Path(args.config_out).resolve().parent) as directory:
        backend=FixtureBackend(directory);backend.fixture_token=uuid.uuid4().hex
        relay=web.Application();relay.router.add_get('/extension',backend.relay)
        rr=web.AppRunner(relay,access_log=None);await rr.setup();site=web.TCPSite(rr,'127.0.0.1',0);await site.start();relay_port=site._server.sockets[0].getsockname()[1]
        device,token=uuid.uuid4().hex,uuid.uuid4().hex
        backend.db.execute('INSERT INTO devices(id,name,token_hash) VALUES(?,?,?)',(device,'native-fixture',mod.digest(token)))
        backend.db.execute('INSERT INTO browser_routes(device,local_port,relay_port) VALUES(?,?,?)',(device,39032,relay_port));backend.db.commit()
        app=backend.routes();app.router.add_get('/fixture/{operation}',backend.control)
        runner=web.AppRunner(app,access_log=None);await runner.setup();site=web.TCPSite(runner,'127.0.0.1',args.listen_port);await site.start();port=site._server.sockets[0].getsockname()[1]
        # The same synthetic token authorizes fixture controls, never production.
        backend.fixture_token=token
        result={'base':f'http://127.0.0.1:{port}','device':device,'token':token,'local_port':39032,'linux_port':port}
        target=Path(args.config_out);target.write_text(json.dumps(result));target.chmod(0o600)
        print('Fixture ready on Linux loopback port',port,flush=True)
        try:await asyncio.Event().wait()
        finally:await runner.cleanup();await rr.cleanup()
if __name__=='__main__':asyncio.run(main())
