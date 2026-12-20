#!/usr/bin/env python3
"""@@name@@ relay/control backend. All durable state is SQLite, never access logs."""
import argparse
import base64
from collections import deque
import asyncio
import hashlib
import hmac
import json
import math
import os
from pathlib import Path
import secrets
import sqlite3
import time
import uuid
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
from browser_bridge import BrowserBridgeHub, BridgeError, UplinkLease, DUPLEX_PROTOCOL
from browser_auth import read_private_relay_key
from aiohttp import web, WSMsgType, ClientConnectionError

MAX_MESSAGE = 12 * 1024 * 1024
FINAL = {'completed', 'failed', 'outcome_unknown', 'expired'}

def digest(s):
    return hashlib.sha256(s.encode()).hexdigest()


def job_lifetime(value):
    try:
        seconds = float(value)
    except (ValueError, TypeError, OverflowError):
        raise web.HTTPBadRequest(text='Invalid job lifetime') from None
    if not math.isfinite(seconds) or isinstance(value, bool):
        raise web.HTTPBadRequest(text='Invalid job lifetime')
    return min(max(seconds, 1), 86400)


class Backend:
    def __init__(self, state, activation_config=None, browser_key_provider=read_private_relay_key, legacy_browser_enabled=True):
        self.browser_key_provider = browser_key_provider
        self.legacy_browser_enabled = legacy_browser_enabled
        self.root = Path(state)
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.root, 0o700)
        self.db = sqlite3.connect(self.root / 'state.sqlite3')
        self.db.row_factory = sqlite3.Row
        self.db.executescript('''
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, name TEXT, token_hash TEXT, revoked INTEGER DEFAULT 0);
        CREATE TABLE IF NOT EXISTS jobs(id TEXT PRIMARY KEY, device TEXT, payload TEXT, created REAL, expires REAL, state TEXT, result TEXT);
        CREATE INDEX IF NOT EXISTS jobs_device ON jobs(device,created);
        ''')
        self.db.execute("""CREATE TABLE IF NOT EXISTS invitations(
            id TEXT PRIMARY KEY, code_hash TEXT UNIQUE, device TEXT UNIQUE, name TEXT,
            expires REAL, revoked INTEGER DEFAULT 0, claim_hash TEXT, used_at REAL)""")
        self.db.execute("CREATE TABLE IF NOT EXISTS browser_routes(device TEXT,local_port INTEGER,relay_port INTEGER UNIQUE,PRIMARY KEY(device,local_port))")
        self.db.commit()
        self.browser_hubs = {}
        key_file = self.root / 'activation.key'
        if not key_file.exists():
            key_file.write_bytes(secrets.token_bytes(32)); os.chmod(key_file, 0o600)
        self.activation_key = key_file.read_bytes()
        self.activation_config = activation_config
        self.activation_attempts = deque()
        admin_file = self.root / 'admin.token'
        if not admin_file.exists():
            admin_file.write_text(secrets.token_urlsafe(32))
            os.chmod(admin_file, 0o600)
        self.admin = admin_file.read_text().strip()
        self.sockets, self.seen, self.waiters, self.streams = {}, {}, {}, {}

    def authorize(self, req, device=False):
        token = req.headers.get('X-Agent-Token', '')
        if not device:
            if not token or not hmac.compare_digest(token, self.admin):
                raise web.HTTPUnauthorized()
            return None
        device_id = req.match_info['device']
        row = self.db.execute('SELECT * FROM devices WHERE id=?', (device_id,)).fetchone()
        if not row or row['revoked'] or not hmac.compare_digest(row['token_hash'], digest(token)):
            raise web.HTTPUnauthorized()
        return device_id

    def device_info(self, row):
        d = dict(row)
        d.pop('token_hash', None)
        d['transport'] = 'wss' if d['id'] in self.sockets else 'poll'
        d['last_seen'] = self.seen.get(d['id'])
        d['online'] = bool(d['last_seen'] and time.time() - d['last_seen'] < 65 and not d['revoked'])
        return d

    def expire_queued(self, device, now):
        # Dispatched jobs must be reconciled with the client journal even after expiry.
        self.db.execute("UPDATE jobs SET state='expired' WHERE device=? AND state='queued' AND (expires IS NULL OR expires<?)",
                        (device, now))

    def pending(self, device):
        self.expire_queued(device, time.time())
        rows = self.db.execute("SELECT * FROM jobs WHERE device=? AND state IN ('queued','dispatched') ORDER BY created LIMIT 32", (device,)).fetchall()
        out = []
        for row in rows:
            out.append({'type': 'command', 'id': row['id'], 'expires': row['expires'], 'payload': json.loads(row['payload'])})
            self.db.execute("UPDATE jobs SET state='dispatched' WHERE id=? AND state='queued'", (row['id'],))
        self.db.commit()
        return out

    async def wake(self, device):
        self.waiters.setdefault(device, asyncio.Event()).set()
        ws = self.sockets.get(device)
        if ws and not ws.closed:
            for msg in self.pending(device):
                try:
                    await ws.send_json(msg)
                except (ClientConnectionError, ConnectionError):
                    # A persisted command survives a disconnect between the
                    # closed check and send. Reconcile it on poll/reconnect.
                    if self.sockets.get(device) is ws:
                        self.sockets.pop(device, None)
                    break

    async def accept(self, device, msg):
        if str(msg.get('type', '')).startswith('remote_'):
            return
        if msg.get('type') == 'heartbeat':
            return
        if msg.get('type') in ('stream_data', 'stream_close', 'stream_opened', 'stream_error'):
            entry = self.streams.get(msg.get('stream'))
            if entry and entry[0] == device and not entry[1].closed:
                await entry[1].send_json(msg)
            return
        if msg.get('type') != 'result':
            raise web.HTTPBadRequest(text='Unknown message type')
        job = self.db.execute('SELECT * FROM jobs WHERE id=? AND device=?', (msg.get('id'), device)).fetchone()
        if not job:
            raise web.HTTPNotFound()
        status = msg.get('state', 'completed')
        if status not in FINAL:
            raise web.HTTPBadRequest(text='Invalid result state')
        if job['state'] not in FINAL:
            self.db.execute('UPDATE jobs SET state=?,result=? WHERE id=?', (status, json.dumps(msg.get('result', {})), job['id']))
            self.db.commit()

    def routes(self):
        app = web.Application(client_max_size=MAX_MESSAGE)
        app.add_routes([
            web.get('/health', self.health),
            web.get('/', self.health),
            web.get('/v1/devices', self.devices),
            web.post('/v1/devices', self.enroll),
            web.post('/v1/invitations', self.invite),
            web.delete('/v1/invitations/{invitation}', self.revoke_invitation),
            web.delete('/v1/devices/{device}', self.revoke),
            web.post('/v1/jobs', self.submit),
            web.get('/v1/jobs/{job}', self.job),
            web.get('/v1/devices/{device}/ws', self.device_ws),
            web.get('/v1/devices/{device}/poll', self.poll),
            web.post('/v1/devices/{device}/results', self.results),
            web.get('/v1/devices/{device}/stream', self.operator_stream),
            web.put('/v1/devices/{device}/browser-route', self.browser_route),
            web.get('/v1/devices/{device}/browser-bridge/status', self.browser_status),
            web.post('/v1/devices/{device}/browser-bridge', self.browser_exchange),
            web.get('/v1/devices/{device}/browser-bridge/ws', self.browser_ws),
        ])
        app.on_shutdown.append(self.shutdown)
        return app

    def activation_routes(self):
        # This listener deliberately exposes no jobs, device list or admin API.
        app = web.Application(client_max_size=8192)
        app.add_routes([web.get('/', self.activation_health), web.post('/v1/activate', self.activate)])
        return app

    async def activation_health(self, req):
        return web.json_response({'service': '@@lower@@-agent-activation', 'version': '0.8.0'})

    def invitation_hash(self, code):
        return hmac.new(self.activation_key, code.encode(), hashlib.sha256).hexdigest()

    async def invite(self, req):
        self.authorize(req)
        if not self.activation_config:
            raise web.HTTPServiceUnavailable(text='Activation is not configured')
        b = await req.json()
        name = str(b.get('name', '')).strip()[:128]
        if not name:
            raise web.HTTPBadRequest(text='A person or computer name is required')
        ttl = min(max(float(b.get('ttl', 86400)), 60), 7*86400)
        alphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ'
        for _ in range(20):
            code = ''.join(secrets.choice(alphabet) for _ in range(6))
            if not self.db.execute('SELECT 1 FROM invitations WHERE code_hash=?', (self.invitation_hash(code),)).fetchone():
                break
        else:
            raise web.HTTPServiceUnavailable(text='Try again')
        invitation, device, expires = uuid.uuid4().hex, uuid.uuid4().hex, time.time()+ttl
        self.db.execute('INSERT INTO invitations(id,code_hash,device,name,expires) VALUES(?,?,?,?,?)',
                        (invitation, self.invitation_hash(code), device, name, expires))
        self.db.commit()
        return web.json_response({'invitation_id': invitation, 'device_id': device, 'name': name,
                                  'code': code, 'expires': expires}, status=201)

    async def revoke_invitation(self, req):
        self.authorize(req)
        row = self.db.execute('SELECT * FROM invitations WHERE id=?', (req.match_info['invitation'],)).fetchone()
        if not row:
            raise web.HTTPNotFound()
        self.db.execute('UPDATE invitations SET revoked=1 WHERE id=?', (row['id'],))
        self.db.commit()
        return web.json_response({'revoked': True})

    async def activate(self, req):
        # Small installation population: a global limit is intentional, so spoofed
        # forwarded IPs cannot evade it. A six-character code is never a device token.
        now = time.time()
        while self.activation_attempts and self.activation_attempts[0] < now-60:
            self.activation_attempts.popleft()
        if len(self.activation_attempts) >= 20:
            return web.json_response({'error': 'rate_limited'}, status=429, headers={'Retry-After': '60'})
        self.activation_attempts.append(now)
        if not self.activation_config:
            return web.json_response({'error': 'unavailable'}, status=503)
        try:
            b = await req.json()
            code = str(b.get('code', '')).strip().upper()
            claim = b.get('claim_secret', '')
            if len(code) != 6 or any(c not in '23456789ABCDEFGHJKLMNPQRSTUVWXYZ' for c in code):
                raise ValueError()
            if not isinstance(claim, str) or len(claim) != 64 or any(c not in '0123456789abcdef' for c in claim):
                raise ValueError()
        except (ValueError, TypeError, AttributeError):
            return web.json_response({'error': 'invalid_code'}, status=400)
        row = self.db.execute('SELECT * FROM invitations WHERE code_hash=?', (self.invitation_hash(code),)).fetchone()
        if not row or row['revoked'] or row['expires'] <= now:
            return web.json_response({'error': 'invalid_or_expired'}, status=410)
        claim_hash = digest(claim)
        if row['claim_hash'] and not hmac.compare_digest(row['claim_hash'], claim_hash):
            return web.json_response({'error': 'already_used'}, status=409)
        token = base64.urlsafe_b64encode(hmac.new(self.activation_key,
            ('device:' + row['device'] + ':' + claim_hash).encode(), hashlib.sha256).digest()).decode().rstrip('=')
        if row['claim_hash']:
            device = self.db.execute('SELECT * FROM devices WHERE id=?', (row['device'],)).fetchone()
            if not device or device['revoked']:
                return web.json_response({'error': 'revoked'}, status=410)
        else:
            # No await in this transaction: one code can be claimed by one install.
            with self.db:
                self.db.execute('INSERT INTO devices(id,name,token_hash) VALUES(?,?,?)',
                                (row['device'], row['name'], digest(token)))
                self.db.execute('UPDATE invitations SET claim_hash=?,used_at=? WHERE id=?',
                                (claim_hash, now, row['id']))
        return web.json_response({'device_id': row['device'], 'token': token, 'name': row['name'],
            'endpoints': self.activation_config['endpoints'],
            'basic_user': self.activation_config.get('basic_user'),
            'basic_password': self.activation_config.get('basic_password')}, headers={'Cache-Control': 'no-store'})

    async def health(self, req):
        return web.json_response({'service': '@@lower@@-agent', 'version': '0.8.0'})

    async def devices(self, req):
        self.authorize(req)
        return web.json_response([self.device_info(r) for r in self.db.execute('SELECT * FROM devices')])

    async def enroll(self, req):
        self.authorize(req)
        body = await req.json()
        device_id, token = uuid.uuid4().hex, secrets.token_urlsafe(32)
        self.db.execute('INSERT INTO devices(id,name,token_hash) VALUES(?,?,?)', (device_id, str(body.get('name', 'Mac'))[:128], digest(token)))
        self.db.commit()
        return web.json_response({'device_id': device_id, 'token': token}, status=201)

    async def revoke(self, req):
        self.authorize(req)
        device = req.match_info['device']
        hub = self.browser_hubs.pop(device, None)
        if hub:
            await hub.close()
        self.db.execute('UPDATE devices SET revoked=1 WHERE id=?', (device,))
        self.db.commit()
        if device in self.sockets:
            await self.sockets[device].close(code=4001, message=b'Revoked')
        return web.json_response({'revoked': True})

    async def submit(self, req):
        self.authorize(req)
        b = await req.json()
        device, job_id, payload = b['device'], b.get('id') or uuid.uuid4().hex, b['payload']
        if payload.get('op') not in ('exec', 'file_read', 'file_write', 'file_stat', 'info', 'computer_start', 'computer_stop', 'computer_status', 'computer_inspect', 'computer_observe', 'computer_cua_observe', 'computer_run_steps', 'computer_screenshot', 'computer_move', 'computer_click', 'computer_drag', 'computer_type', 'computer_key', 'computer_scroll', 'computer_wait', 'computer_think', 'browser_local_setup', 'browser_local_status', 'browser_goal', 'browser_extension_status', 'browser_extension_goal', 'browser_extension_start', 'browser_extension_command', 'browser_extension_end'):
            raise web.HTTPBadRequest(text='Unsupported operation')
        if not self.db.execute('SELECT 1 FROM devices WHERE id=? AND revoked=0', (device,)).fetchone():
            raise web.HTTPNotFound(text='Device not found')
        data = json.dumps(payload, sort_keys=True)
        row = self.db.execute('SELECT * FROM jobs WHERE id=?', (job_id,)).fetchone()
        if row:
            if row['device'] != device or row['payload'] != data:
                raise web.HTTPConflict(text='Request ID reused with different contents')
        else:
            created = time.time()
            expires = created + job_lifetime(b.get('ttl', 300))
            self.db.execute('INSERT INTO jobs VALUES(?,?,?,?,?,?,?)',
                            (job_id, device, data, created, expires, 'queued', None))
            self.db.commit()
        await self.wake(device)
        return web.json_response({'id': job_id}, status=202)

    async def job(self, req):
        self.authorize(req)
        job_id = req.match_info['job']
        query = 'SELECT * FROM jobs WHERE id=?'
        row = self.db.execute(query, (job_id,)).fetchone()
        if not row:
            raise web.HTTPNotFound()
        # Offline devices may never poll. Do not dispatch work just to read its status.
        now = time.time()
        if row['state'] == 'queued' and (row['expires'] is None or row['expires'] < now):
            with self.db:
                self.expire_queued(row['device'], now)
            row = self.db.execute(query, (job_id,)).fetchone()
        d = dict(row)
        d['payload'], d['result'] = json.loads(d['payload']), json.loads(d['result']) if d['result'] else None
        return web.json_response(d)

    async def device_ws(self, req):
        device = self.authorize(req, True)
        # Refuse simultaneous active controllers for one identity; reconnect closes old socket first.
        ws = web.WebSocketResponse(heartbeat=15, max_msg_size=MAX_MESSAGE)
        await ws.prepare(req)
        old = self.sockets.get(device)
        self.sockets[device] = ws
        if old:
            await old.close(code=4000, message=b'Replaced')
        self.seen[device] = time.time()
        await ws.send_json({'type': 'hello', 'version': '0.8.0'})
        for msg in self.pending(device):
            await ws.send_json(msg)
        try:
            async for msg in ws:
                if msg.type in (WSMsgType.TEXT, WSMsgType.BINARY):
                    self.authorize(req, True)
                    self.seen[device] = time.time()
                    b = json.loads(msg.data)
                    await self.accept(device, b)
                    if b.get('type') == 'result':
                        await ws.send_json({'type': 'ack', 'id': b['id']})
                    elif b.get('type') == 'heartbeat':
                        await ws.send_json({'type': 'heartbeat'})
                    for pending in self.pending(device):
                        await ws.send_json(pending)
        finally:
            if self.sockets.get(device) is ws:
                self.sockets.pop(device, None)
                for sid, (d, client) in list(self.streams.items()):
                    if d == device:
                        await client.close(code=4002, message=b'Device disconnected')
        return ws

    async def poll(self, req):
        device = self.authorize(req, True)
        self.seen[device] = time.time()
        event = self.waiters.setdefault(device, asyncio.Event())
        event.clear()
        messages = self.pending(device)
        if not messages:
            try:
                await asyncio.wait_for(event.wait(), 20)
            except asyncio.TimeoutError:
                pass
            self.authorize(req, True)
            messages = self.pending(device)
        self.seen[device] = time.time()
        return web.json_response({'messages': messages})

    async def results(self, req):
        device = self.authorize(req, True)
        msg = await req.json()
        await self.accept(device, msg)
        self.seen[device] = time.time()
        return web.json_response({'ack': msg.get('id')})

    async def operator_stream(self, req):
        self.authorize(req)
        device = req.match_info['device']
        remote = self.sockets.get(device)
        if not remote or remote.closed:
            raise web.HTTPConflict(text='Streams need an active WebSocket device connection')
        kind = req.query.get('kind', 'tcp')
        if kind not in ('tcp', 'pty'):
            raise web.HTTPBadRequest()
        sid = uuid.uuid4().hex
        ws = web.WebSocketResponse(heartbeat=15, max_msg_size=512*1024)
        await ws.prepare(req)
        self.streams[sid] = (device, ws)
        msg = {'type': 'stream_open', 'stream': sid, 'kind': kind}
        if kind == 'tcp':
            try:
                port = int(req.query['port'])
            except (KeyError, ValueError):
                await ws.close(code=4003)
                return ws
            if not 1 <= port <= 65535:
                await ws.close(code=4003)
                return ws
            msg.update(host=req.query.get('host', '127.0.0.1'), port=port)
        else:
            msg.update(cwd=req.query.get('cwd', ''), cols=100, rows=30)
        try:
            await remote.send_json(msg)
            async for frame in ws:
                if frame.type == WSMsgType.TEXT:
                    self.authorize(req)
                    data = json.loads(frame.data)
                    if data.get('type') in ('stream_data', 'stream_close', 'stream_resize'):
                        data['stream'] = sid
                        await remote.send_json(data)
        finally:
            self.streams.pop(sid, None)
            if not remote.closed:
                await remote.send_json({'type': 'stream_close', 'stream': sid})
        return ws

    async def browser_route(self, req):
        self.authorize(req)
        device = req.match_info['device']
        if not self.db.execute('SELECT 1 FROM devices WHERE id=? AND revoked=0', (device,)).fetchone():
            raise web.HTTPNotFound()
        body = await req.json()
        local, relay = body.get('local_port'), body.get('relay_port')
        if type(local) is not int or type(relay) is not int or not 1024 <= local <= 65535 or not 1024 <= relay <= 65535:
            raise web.HTTPBadRequest()
        try:
            self.db.execute('INSERT INTO browser_routes(device,local_port,relay_port) VALUES(?,?,?) ON CONFLICT(device,local_port) DO UPDATE SET relay_port=excluded.relay_port', (device, local, relay))
            self.db.commit()
        except sqlite3.IntegrityError:
            raise web.HTTPConflict(text='Relay port already belongs to another browser route')
        old = self.browser_hubs.pop(device, None)
        if old:
            await old.close()
        return web.json_response({'device': device, 'local_port': local, 'relay_port': relay})

    def browser_hub(self, device):
        if not self.legacy_browser_enabled:
            raise web.HTTPServiceUnavailable(text="Legacy browser bridge disabled; use the own @@name@@ channel")
        routes = {r['local_port']: r['relay_port'] for r in self.db.execute('SELECT * FROM browser_routes WHERE device=?', (device,))}
        if not routes:
            raise web.HTTPForbidden(text='Browser route is not configured')
        hub = self.browser_hubs.get(device)
        if hub is None or hub.retired:
            hub = self.browser_hubs[device] = BrowserBridgeHub(routes, self.browser_key_provider)
        return hub

    async def browser_status(self, req):
        self.authorize(req)
        device = req.match_info['device']
        hub = self.browser_hubs.get(device)
        return web.json_response({'routes': [dict(r) for r in self.db.execute('SELECT local_port,relay_port FROM browser_routes WHERE device=?', (device,))],
            'connections': len(hub.channels) if hub else 0,
            'uplink_recent': bool(hub and time.monotonic() - hub.last_contact < 3),
            'buffered_bytes': hub.upload_bytes + hub.download_bytes if hub else 0,
            'diagnostics': hub.diagnostics() if hub else None})

    async def browser_exchange(self, req):
        device = self.authorize(req, True)
        try:
            result = await self.browser_hub(device).exchange(await req.json(), wait=1)
        except (BridgeError, ValueError, AttributeError, TypeError):
            raise web.HTTPBadRequest(text='Invalid browser bridge envelope')
        self.authorize(req, True)
        return web.json_response(result)

    async def browser_ws(self, req):
        device = self.authorize(req, True)
        hub = self.browser_hub(device)
        ws = web.WebSocketResponse(heartbeat=10, max_msg_size=MAX_MESSAGE)
        await ws.prepare(req)
        return await self.serve_browser_uplink(req, ws, hub)

    async def serve_browser_uplink(self, req, ws, hub):
        # This socket is ONLY an uplink, never owns the extension channels.
        duplex = req.query.get('transport') == DUPLEX_PROTOCOL
        lease = UplinkLease(DUPLEX_PROTOCOL if duplex else 'legacy-ws')
        first = True

        async def receive():
            nonlocal first
            async for frame in ws:
                if frame.type not in (WSMsgType.TEXT, WSMsgType.BINARY):
                    continue
                self.authorize(req, True)
                data = json.loads(frame.data)
                if duplex:
                    result = await hub.receive(data, lease=lease, claim=first)
                    if result:
                        if not first:
                            raise BridgeError('server epoch changed on established uplink')
                        # A reset is terminal for this transport incarnation.
                        await ws.send_json({**result, 'transport': DUPLEX_PROTOCOL})
                        return
                else:
                    result = await hub.exchange(data, wait=.5, lease=lease, claim=first)
                    self.authorize(req, True)
                    await ws.send_json(result)
                first = False

        async def publish():
            sent = 0
            while not lease.retired.is_set():
                await lease.activity.wait()
                lease.activity.clear()
                if first:
                    # First valid envelope claims the lease and wakes us again.
                    continue
                while True:
                    result = await hub.snapshot(after=sent, lease=lease)
                    self.authorize(req, True)
                    hub.assert_uplink(lease)
                    await self.send_browser_publication(ws, {**result, 'transport': DUPLEX_PROTOCOL})
                    hub.assert_uplink(lease)
                    if result['events']:
                        sent = result['events'][-1]['seq']
                    sent = max(sent, hub.down_ack)
                    # A sent cursor is local to this socket; ACK alone frees data.
                    if sent >= hub.down_seq:
                        break

        tasks = [asyncio.create_task(receive()), asyncio.create_task(lease.retired.wait())]
        if duplex:
            tasks.append(asyncio.create_task(publish()))
        close_code, close_message = 1000, b''
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        except (BridgeError, ValueError, AttributeError, TypeError):
            close_code, close_message = 4003, b'Invalid bridge envelope'
        finally:
            lease.retired.set()
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await ws.close(code=close_code, message=close_message)
        return ws

    async def send_browser_publication(self, ws, result):
        """Single duplex writer; separate hook permits delayed-ACK transport fixtures."""
        await ws.send_json(result)

    async def shutdown(self, app):
        if app.get('activation_runner'):
            await app['activation_runner'].cleanup()
        for ws in list(self.sockets.values()):
            await ws.close(code=1001)
        await asyncio.gather(*(h.close() for h in list(self.browser_hubs.values())), return_exceptions=True)
        self.db.close()

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--state', required=True)
    ap.add_argument('--port', type=int, default=4670)
    ap.add_argument('--activation-config')
    ap.add_argument('--activation-port', type=int, default=4671)
    ap.add_argument('--disable-legacy-browser-bridge', action='store_true')
    a = ap.parse_args()
    os.umask(0o077)
    activation = json.loads(Path(a.activation_config).read_text()) if a.activation_config else None
    backend = Backend(a.state, activation_config=activation, legacy_browser_enabled=not a.disable_legacy_browser_bridge)
    app = backend.routes()
    if activation:
        async def start_activation(app):
            runner = web.AppRunner(backend.activation_routes(), access_log=None)
            await runner.setup()
            await web.TCPSite(runner, '127.0.0.1', a.activation_port).start()
            app['activation_runner'] = runner
        app.on_startup.append(start_activation)
    web.run_app(app, host='127.0.0.1', port=a.port, access_log=None, print=None)

if __name__ == '__main__':
    main()
