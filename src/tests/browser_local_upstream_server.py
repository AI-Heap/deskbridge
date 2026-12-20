"""Synthetic loopback relay only. Never imports/starts OpenClaw or a browser."""
import argparse
import asyncio
import json
import secrets
import socket
import sys
import time
from pathlib import Path
from aiohttp import web, WSMsgType
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'server'))
from browser_auth import encode, key_id, proof

KEY = bytes(range(32))  # Public fixture, never credentials.
class Fixture:
    def __init__(self):
        self.mode = 'normal'
        self.connections = 0
        self.active = 0
        self.cloud = 0
        self.frames = []
        self.pongs = 0
        self.authenticated = 0
        self.forbidden = 0
        self.sockets = []
    async def report(self, request):
        result={k:getattr(self,k) for k in ('connections','active','cloud','frames','pongs','authenticated','forbidden')}
        result['socket_states']=[dict(closed=ws.closed,close_code=ws.close_code,transport_closing=transport.is_closing() if transport else None) for ws,transport in self.sockets]
        return web.json_response(result)
    async def set_mode(self, request):
        self.mode = request.match_info['mode']
        self.frames = []
        return web.json_response({'ok':True})
    async def cloud_handler(self, request):
        self.cloud += 1
        return web.Response(status=503)
    async def extension(self, request):
        self.connections += 1
        mode = self.mode
        if mode == 'redirect':
            raise web.HTTPFound('/cloud')
        if request.headers.get('Origin') != 'chrome-extension://kcdjddhmeafeomebliikmbpblkmkfoig' or request.headers.get('Sec-WebSocket-Protocol') != 'openclaw-extension-relay.v2':
            self.forbidden += 1
            return web.Response(status=403)
        if any(name in request.headers for name in ('Authorization','X-Agent-Token','Cookie')):
            self.forbidden += 1
            return web.Response(status=403)
        ws = web.WebSocketResponse(protocols=[] if mode in ('missing-protocol','wrong-protocol') else ['openclaw-extension-relay.v2'], max_msg_size=4*1024*1024)
        if mode == 'wrong-protocol':ws.headers['Sec-WebSocket-Protocol']='wrong-relay-protocol'
        await ws.prepare(request)
        self.active += 1
        self.sockets.append((ws,request.transport))
        try:
            if mode in ('missing-protocol','wrong-protocol'):
                async for frame in ws:
                    if frame.type==WSMsgType.TEXT:self.frames.append(json.loads(frame.data))
                return ws
            hello = await ws.receive_json(timeout=3)
            assert set(hello)=={'type','v','keyId','clientNonce'} and hello['type']=='auth.hello' and hello['v']==2 and hello['keyId']==key_id(KEY)
            if mode == 'stall':
                async for frame in ws:
                    if frame.type == WSMsgType.TEXT: self.frames.append(json.loads(frame.data))
                return ws
            now=int(time.time()*1000)
            fields=dict(keyId=key_id(KEY),instanceId=encode(secrets.token_bytes(16)),sessionId=encode(secrets.token_bytes(16)),clientNonce=hello['clientNonce'],serverNonce=encode(secrets.token_bytes(32)),issuedAtMs=now,expiresAtMs=now+10000,role='extension',transport='websocket',method='GET',resource='/extension',flow='extension')
            challenge=dict(fields,type='auth.challenge',v=2,serverProof=proof(KEY,'server',fields))
            if mode == 'bad-proof': challenge['serverProof']=encode(bytes(32))
            await ws.send_json(challenge)
            if mode == 'bad-proof':
                async for frame in ws:
                    if frame.type==WSMsgType.TEXT:self.frames.append(json.loads(frame.data))
                return ws
            answer=await ws.receive_json(timeout=3)
            assert answer==dict(type='auth.response',v=2,sessionId=fields['sessionId'],clientProof=proof(KEY,'client',fields))
            accepted=dict(type='auth.ok',v=2,sessionId=fields['sessionId'],acceptProof=proof(KEY,'accept',fields,answer['clientProof']))
            if mode == 'bad-accept':accepted['acceptProof']=encode(bytes(32))
            await ws.send_json(accepted)
            if mode == 'bad-accept':
                async for frame in ws:
                    if frame.type==WSMsgType.TEXT:self.frames.append(json.loads(frame.data))
                return ws
            self.authenticated+=1
            async for frame in ws:
                if frame.type!=WSMsgType.TEXT:continue
                item=json.loads(frame.data)
                if item.get('type')=='pong':self.pongs+=1;continue
                self.frames.append(item)
                if item.get('type')=='hello':
                    await ws.send_json({'type':'ping'})
                    if mode=='normal':
                        await ws.send_json({'type':'cdp','seq':11,'method':'Fixture.only','params':{}})
                    elif mode=='expired':
                        await ws.send_json({'type':'cdp','seq':99,'method':'Input.fixture','expires':time.time()-1})
                    elif mode=='oversize':
                        await ws.send_str(json.dumps({'type':'cdp','seq':99,'padding':'x'*(4*1024*1024)}))
                    elif mode=='disconnect':
                        await ws.close();break
        except (ConnectionError, asyncio.TimeoutError):
            pass
        finally:
            self.active-=1
        return ws

async def main(args):
    fixture=Fixture();app=web.Application()
    app.router.add_get('/extension',fixture.extension)
    app.router.add_get('/report',fixture.report)
    app.router.add_get('/mode/{mode}',fixture.set_mode)
    app.router.add_route('*','/cloud',fixture.cloud_handler)
    app.router.add_route('*','/cloud/{tail:.*}',fixture.cloud_handler)
    runner=web.AppRunner(app);await runner.setup()
    site=web.TCPSite(runner,'127.0.0.1',0);await site.start()
    port=site._server.sockets[0].getsockname()[1]
    with socket.socket() as candidate:
        candidate.bind(('127.0.0.1',0));local_port=candidate.getsockname()[1]
    Path(args.config_out).write_text(json.dumps(dict(base=f'http://127.0.0.1:{port}',relay=f'ws://127.0.0.1:{port}/extension',local_port=local_port)))
    try:await asyncio.Event().wait()
    finally:await runner.cleanup()
if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--config-out',required=True)
    asyncio.run(main(parser.parse_args()))
