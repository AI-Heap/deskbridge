#!/usr/bin/env python3
"""Explicit-device CLI. Operator secrets come only from a 0600 configuration file.

Device scope: never silently switch from the current user's computer to another
person's computer. Name whose computer and why, and obtain explicit confirmation
before that switch; existing technical access is not consent. Work on the current
user's computer within their request needs no extra connection-by-connection approval.
"""
import argparse
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import sys
import time
import uuid
from aiohttp import ClientSession, ClientTimeout, WSMsgType

class Client:
    def __init__(self, config, session):
        self.config, self.session = config, session
        self.endpoint = config['endpoint'].rstrip('/')
        self.headers = {'X-Agent-Token': config['token']}
        if config.get('basic_user'):
            auth = base64.b64encode((config['basic_user']+':'+config['basic_password']).encode()).decode()
            self.headers['Authorization'] = 'Basic '+auth

    async def request(self, method, path, body=None):
        async with self.session.request(method, self.endpoint+path, json=body, headers=self.headers) as r:
            if r.status >= 300:
                raise RuntimeError(f'HTTP {r.status}: {(await r.text())[:300]}')
            return await r.json()

    async def job(self, device, payload, request_id=None, wait=120):
        r = await self.request('POST', '/v1/jobs', {'device': device, 'id': request_id or uuid.uuid4().hex, 'payload': payload})
        deadline = time.monotonic()+wait
        while True:
            status = await self.request('GET', '/v1/jobs/'+r['id'])
            if status['state'] in ('completed', 'failed', 'expired', 'outcome_unknown'):
                return status
            if time.monotonic() >= deadline:
                return {'id': r['id'], 'state': status['state'], 'note': 'Still pending; inspect with jobs'}
            await asyncio.sleep(.25)

    async def value(self, device, payload):
        r = await self.job(device, payload)
        if r['state'] != 'completed':
            raise RuntimeError(json.dumps(r, ensure_ascii=False))
        return r['result']

    async def upload(self, device, src, dst, resume=False):
        total = Path(src).stat().st_size
        offset = 0
        if resume:
            st = await self.value(device, {'op': 'file_stat', 'path': dst})
            offset = st['size']
            if offset > total:
                raise RuntimeError('Remote file is larger than local source')
            h = hashlib.sha256()
            with open(src, 'rb') as f:
                remaining = offset
                while remaining:
                    chunk = f.read(min(262144, remaining))
                    if not chunk: raise RuntimeError('Source changed during resume')
                    h.update(chunk); remaining -= len(chunk)
            if h.hexdigest() != st['sha256']:
                raise RuntimeError('Remote prefix differs; destination was not modified')
        with open(src, 'rb') as f:
            f.seek(offset)
            first = not resume
            while True:
                data = f.read(262144)
                if not data and not first:
                    break
                await self.value(device, {'op': 'file_write', 'path': dst, 'mode': 'create' if first else 'append', 'offset': offset, 'data': base64.b64encode(data).decode()})
                offset += len(data); first = False
        st = await self.value(device, {'op': 'file_stat', 'path': dst})
        h = hashlib.sha256()
        with open(src, 'rb') as f:
            for chunk in iter(lambda: f.read(262144), b''): h.update(chunk)
        if st['sha256'] != h.hexdigest() or st['size'] != total:
            raise RuntimeError('Final SHA-256 or size mismatch')
        return {'bytes': offset, 'sha256': st['sha256'], 'verified': True}

    async def download(self, device, src, dst, resume=False):
        st = await self.value(device, {'op': 'file_stat', 'path': src})
        offset = Path(dst).stat().st_size if resume and Path(dst).exists() else 0
        if offset > st['size']: raise RuntimeError('Local file is larger than remote source')
        with open(dst, 'ab' if resume else 'xb') as f:
            while offset < st['size']:
                r = await self.value(device, {'op': 'file_read', 'path': src, 'offset': offset, 'length': 262144})
                data = base64.b64decode(r['data'], validate=True)
                if not data: raise RuntimeError('Source truncated during transfer')
                f.write(data); f.flush(); offset += len(data)
        h = hashlib.sha256()
        with open(dst, 'rb') as f:
            for chunk in iter(lambda: f.read(262144), b''): h.update(chunk)
        if h.hexdigest() != st['sha256']:
            raise RuntimeError('SHA-256 mismatch; resume prefix or remote source changed')
        return {'bytes': offset, 'sha256': st['sha256'], 'verified': True}

    async def stream(self, device, kind, **params):
        return await self.session.ws_connect(self.endpoint+f'/v1/devices/{device}/stream', headers=self.headers, params={'kind': kind, **params}, heartbeat=15, max_msg_size=512*1024)

    async def tunnel(self, a):
        async def connect(reader, writer):
            ws = None
            try:
                ws = await self.stream(a.device, 'tcp', host=a.host, port=str(a.remote_port))
                hello = await ws.receive_json(timeout=15)
                if hello.get('type') != 'stream_opened': raise RuntimeError(str(hello))
                async def outgoing():
                    while data := await reader.read(32768):
                        await ws.send_json({'type': 'stream_data', 'data': base64.b64encode(data).decode()})
                async def incoming():
                    async for msg in ws:
                        if msg.type != WSMsgType.TEXT: break
                        b = json.loads(msg.data)
                        if b['type'] == 'stream_data':
                            writer.write(base64.b64decode(b['data'])); await writer.drain()
                        else: break
                tasks = [asyncio.create_task(outgoing()), asyncio.create_task(incoming())]
                _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                for t in pending: t.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)
            except Exception as e:
                print(f'Tunnel connection closed: {e}', file=sys.stderr)
            finally:
                if ws: await ws.close()
                writer.close(); await writer.wait_closed()
        server = await asyncio.start_server(connect, '127.0.0.1', a.local_port)
        print(json.dumps({'listen': '127.0.0.1', 'port': server.sockets[0].getsockname()[1]}), flush=True)
        async with server: await server.serve_forever()

    async def terminal(self, a):
        import termios
        import tty
        fd = sys.stdin.fileno()
        original = termios.tcgetattr(fd) if os.isatty(fd) else None
        ws = await self.stream(a.device, 'pty', cwd=a.cwd or '')
        queue = asyncio.Queue(maxsize=16)
        loop = asyncio.get_running_loop()
        stdin_open = True
        def read_stdin():
            nonlocal stdin_open
            data = os.read(fd, 32768)
            queue.put_nowait(data)
            if not data:
                stdin_open = False
            if not stdin_open or queue.full():
                loop.remove_reader(fd)
        async def outgoing():
            while True:
                data = await queue.get()
                if not data: break
                if stdin_open: loop.add_reader(fd, read_stdin)
                await ws.send_json({'type': 'stream_data', 'data': base64.b64encode(data).decode()})
            await ws.send_json({'type': 'stream_close'})
        sender = None
        try:
            hello = await ws.receive_json(timeout=15)
            if hello.get('type') != 'stream_opened': raise RuntimeError(str(hello))
            if original: tty.setraw(fd)
            loop.add_reader(fd, read_stdin)
            sender = asyncio.create_task(outgoing())
            async for msg in ws:
                if msg.type != WSMsgType.TEXT: break
                b = json.loads(msg.data)
                if b['type'] == 'stream_data': os.write(sys.stdout.fileno(), base64.b64decode(b['data']))
                else: break
        finally:
            loop.remove_reader(fd)
            if sender: sender.cancel()
            if original: termios.tcsetattr(fd, termios.TCSADRAIN, original)
            await ws.close()

async def run(a):
    config = json.loads(Path(a.config).read_text())
    async with ClientSession(timeout=ClientTimeout(total=180)) as session:
        c = Client(config, session)
        if a.action == 'invite': result = await c.request('POST', '/v1/invitations', {'name': a.name, 'ttl': a.hours*3600})
        elif a.action == 'revoke-invite': result = await c.request('DELETE', '/v1/invitations/'+a.id)
        elif a.action == 'browser-bridge':
            if a.command == 'configure':
                result = await c.request('PUT', f'/v1/devices/{a.device}/browser-route', {'local_port': a.local_port, 'relay_port': a.relay_port})
            else:
                result = await c.request('GET', f'/v1/devices/{a.device}/browser-bridge/status')
        elif a.action == 'computer':
            payload = {'op': 'computer_'+a.command}
            for key in ('session', 'app', 'window_id', 'limit', 'display', 'width', 'x', 'y', 'to_x', 'to_y', 'image_width', 'ref', 'button', 'count', 'lines', 'key', 'seconds', 'since'):
                value = getattr(a, key, None)
                if value is not None: payload[key] = value
            if a.command == 'start':
                payload.update(reason=a.why_gui, alternatives_checked=True)
            if a.command == 'cua-observe': payload['op'] = 'computer_cua_observe'
            if a.command == 'run-steps':
                payload['op'] = 'computer_run_steps'
                plan = json.loads(Path(a.plan).read_text())
                if not isinstance(plan, dict) or set(plan) - {'steps', 'timeout_seconds'}:
                    raise ValueError('Plan must contain steps and optional timeout_seconds only')
                payload.update(plan)
            if a.command == 'type':
                payload['text'] = Path(a.text_file).read_text() if a.text_file else sys.stdin.read(8193)
            result = await c.value(a.device, payload)
            if a.command == 'screenshot':
                data = base64.b64decode(result.pop('image_base64'), validate=True)
                with open(a.output, 'xb') as output: output.write(data)
                result.update(output=a.output, bytes=len(data))
        elif a.action == 'devices': result = await c.request('GET', '/v1/devices')
        elif a.action == 'jobs': result = await c.request('GET', '/v1/jobs/'+a.id)
        elif a.action == 'status': result = await c.value(a.device, {'op': 'info'})
        elif a.action == 'exec':
            argv = a.argv[1:] if a.argv and a.argv[0] == '--' else a.argv
            if not argv: raise RuntimeError('Program arguments required after --')
            result = await c.job(a.device, {'op': 'exec', 'argv': argv, 'cwd': a.cwd or config.get('workspace', ''), 'timeout': a.timeout}, a.request_id, a.wait)
        elif a.action == 'upload': result = await c.upload(a.device, a.local, a.remote, a.resume)
        elif a.action == 'download': result = await c.download(a.device, a.remote, a.local, a.resume)
        elif a.action == 'tunnel': return await c.tunnel(a)
        elif a.action == 'terminal': return await c.terminal(a)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        if isinstance(result, dict) and result.get('state') in ('failed', 'outcome_unknown', 'expired'): return 2
        if a.action == 'exec' and result.get('state') == 'completed': return min(max(result['result'].get('exit_code', 0), 0), 255)
    return 0

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--config', default=os.path.expanduser('~/.config/@@lower@@-agent/operator.json'))
    sub = p.add_subparsers(dest='action', required=True)
    sub.add_parser('devices')
    invite = sub.add_parser('invite'); invite.add_argument('--name', required=True); invite.add_argument('--hours', type=float, default=24)
    revoke = sub.add_parser('revoke-invite'); revoke.add_argument('id')
    bridge = sub.add_parser('browser-bridge', help='Configure isolated localhost extension transport; no browser credentials in output')
    bridge_commands = bridge.add_subparsers(dest='command', required=True)
    for action in ('configure', 'status'):
        command = bridge_commands.add_parser(action); command.add_argument('--device', required=True)
        if action == 'configure':
            command.add_argument('--local-port', type=int, default=24789)
            command.add_argument('--relay-port', type=int, required=True)
    computer = sub.add_parser('computer', help='Prefer terminal/API/text snapshots; start requires an explicit GUI rationale')
    commands = computer.add_subparsers(dest='command', required=True)
    for action in ['start', 'stop', 'status', 'inspect', 'screenshot', 'move', 'click', 'drag', 'type', 'key', 'scroll', 'wait', 'think', 'observe', 'cua-observe', 'run-steps']:
        command = commands.add_parser(action); command.add_argument('--device', required=True)
        if action not in ('start', 'status'): command.add_argument('--session', required=True)
        if action == 'start': command.add_argument('--why-gui', required=True); command.add_argument('--app'); command.add_argument('--window-id', type=int)
        if action == 'run-steps': command.add_argument('--plan', required=True)
        if action in ('observe', 'cua-observe'): command.add_argument('--since')
        if action in ('inspect', 'observe', 'cua-observe'): command.add_argument('--app'); command.add_argument('--limit', type=int, default=160)
        if action == 'screenshot':
            command.add_argument('--output', required=True); command.add_argument('--width', type=int, default=1280); command.add_argument('--display', type=int)
        if action in ('move', 'click', 'drag'):
            command.add_argument('--x', type=float); command.add_argument('--y', type=float)
            command.add_argument('--display', type=int); command.add_argument('--image-width', type=float)
        if action == 'click': command.add_argument('--ref'); command.add_argument('--button', choices=['left','right'], default='left'); command.add_argument('--count', type=int, default=1)
        if action == 'drag': command.add_argument('--to-x', type=float, required=True); command.add_argument('--to-y', type=float, required=True)
        if action == 'type':
            text = command.add_mutually_exclusive_group(required=True); text.add_argument('--text-file'); text.add_argument('--stdin', action='store_true')
        if action == 'key': command.add_argument('--key', required=True)
        if action == 'scroll': command.add_argument('--lines', type=int, default=-3)
        if action in ('wait', 'think'): command.add_argument('--seconds', type=float, default=600 if action == 'think' else 1)
    j = sub.add_parser('jobs'); j.add_argument('id')
    for op in ['status', 'exec', 'upload', 'download', 'tunnel', 'terminal']:
        q = sub.add_parser(op); q.add_argument('--device', required=True)
        if op in ('exec', 'terminal'): q.add_argument('--cwd')
        if op == 'exec':
            q.add_argument('--timeout', type=float, default=60); q.add_argument('--wait', type=float, default=120); q.add_argument('--request-id'); q.add_argument('argv', nargs=argparse.REMAINDER)
        if op in ('upload', 'download'):
            q.add_argument('--local', required=True); q.add_argument('--remote', required=True); q.add_argument('--resume', action='store_true')
        if op == 'tunnel':
            q.add_argument('--host', default='127.0.0.1'); q.add_argument('--remote-port', required=True, type=int); q.add_argument('--local-port', type=int, default=0)
    try: raise SystemExit(asyncio.run(run(p.parse_args())))
    except (RuntimeError, OSError, ValueError) as e:
        print(str(e), file=sys.stderr); raise SystemExit(1)
    except KeyboardInterrupt: pass
if __name__ == '__main__': main()
