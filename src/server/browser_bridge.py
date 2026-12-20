"""Resumable extension-frame transport; endpoint sockets outlive uplink connections.
No relay key is copied here. The official relay performs the unchanged v2 proof.
State is deliberately connection-scoped: a backend restart resets local sockets,
never replays browser input into a replacement authenticated session.
"""
import asyncio
import json
import re
import time
import uuid
from collections import deque
from aiohttp import ClientSession, WSMsgType
from browser_auth import authenticate, read_private_relay_key

PROTOCOL = 'openclaw-extension-relay.v2'
MAX_BYTES = 8 * 1024 * 1024
MAX_FRAME = 4 * 1024 * 1024
MAX_BATCH = 128
MAX_BATCH_BYTES = 10 * 1024 * 1024  # below the native WebSocket's 12 MiB envelope
PENDING_POLL_WAIT = 0.05
PENDING_RESPONSE_LEASE = 20
DUPLEX_PROTOCOL = 'duplex-v1'
CAPACITY_WAIT = 8
# Debugger initialization is concurrent across tabs and can outlive the short
# input-delivery window. This allowlist never includes evaluation, navigation,
# script injection or input. Generation fencing and first-delivery rules remain.
SETUP_DELIVERY_TTL = 10
SETUP_METHODS = frozenset({
    'Runtime.enable', 'Runtime.disable', 'Runtime.runIfWaitingForDebugger',
    'Page.enable', 'Page.disable', 'Page.getFrameTree',
    'Page.setLifecycleEventsEnabled', 'Page.createIsolatedWorld',
    'Network.enable', 'Network.disable', 'Log.enable', 'Log.disable',
    'DOM.enable', 'DOM.disable', 'DOM.getDocument',
    'Target.getTargetInfo', 'Target.getTargets', 'Target.setAutoAttach',
})

def delivery_ttl(frame):
    if frame.get('type') in ('attach', 'detach') or (
            frame.get('type') == 'cdp' and frame.get('method') in SETUP_METHODS):
        return SETUP_DELIVERY_TTL
    return 2

class BridgeError(ValueError):
    pass

class UplinkLease:
    """A transport incarnation, never the owner of extension sockets."""
    def __init__(self, mode='legacy-ws'):
        self.retired = asyncio.Event()
        self.activity = asyncio.Event()
        self.mode = mode

class Channel:
    def __init__(self, hub, identity, relay_port, origin):
        self.hub, self.identity, self.origin = hub, identity, origin
        self.ws = None
        self.hello = False
        self.input = asyncio.Queue(maxsize=128)
        self.pending = {}
        self.closing = False
        self.task = asyncio.create_task(self.run(relay_port))

    async def run(self, port):
        try:
            async with self.hub.session.ws_connect(
                    f'http://127.0.0.1:{port}/extension', protocols=(PROTOCOL,),
                    headers={'Origin': self.origin}, max_msg_size=MAX_FRAME,
                    heartbeat=15, autoping=True) as ws:
                self.ws = ws
                if ws.protocol != PROTOCOL:
                    raise BridgeError('v2 subprotocol required')
                await asyncio.wait_for(authenticate(ws, self.hub.key_provider()), 10)
                writer = asyncio.create_task(self.write(ws))
                try:
                    async for msg in ws:
                        if msg.type != WSMsgType.TEXT:
                            break
                        data = json.loads(msg.data)
                        self.hub.note('relay_received', data)
                        if data.get('type') == 'ping':
                            # Relay keepalive is independent of the Mac's uplink.
                            await ws.send_json({'type': 'pong'})
                            continue
                        if type(data.get('seq')) is int:
                            now = time.monotonic()
                            if len(self.pending) >= 256:
                                self.pending.pop(next(iter(self.pending)))
                            self.pending[data['seq']] = {'started': now,
                                'deadline': now + PENDING_RESPONSE_LEASE,
                                **self.hub.frame_metadata(data)}
                            # Never deliver a timed-out browser action after an outage.
                            if time.monotonic() - self.hub.last_contact > 3:
                                await self.reject(data)
                                continue
                            expires = time.time() + delivery_ttl(data)
                        else:
                            expires = time.time() + 20
                        self.hub.push(self.identity, msg.data, expires, data)
                finally:
                    writer.cancel()
                    await asyncio.gather(writer, return_exceptions=True)
        except (Exception, asyncio.CancelledError):
            pass
        finally:
            self.closing = True
            self.pending.clear()
            while not self.input.empty():
                self.hub.upload_bytes -= len(self.input.get_nowait().encode())
            self.hub.capacity.set()
            self.hub.closed(self.identity, self)

    async def reject(self, command):
        self.pending.pop(command.get('seq'), None)
        if self.ws and not self.ws.closed:
            rejection = {'type': 'error', 'seq': command.get('seq'),
                         'message': 'Local browser agent uplink unavailable; action not replayed'}
            await self.ws.send_json(rejection)
            self.hub.note('relay_rejected', rejection)

    async def write(self, ws):
        while True:
            text = await self.input.get()
            try:
                if json.loads(text).get('type') == 'hello':
                    self.hello = True
                await ws.send_str(text)
                frame = json.loads(text)
                self.hub.note('relay_sent', frame)
                if frame.get('type') in ('result', 'error'):
                    pending = self.pending.pop(frame.get('seq'), None)
                    if pending:
                        elapsed = round((time.monotonic()-pending['started'])*1000)
                        self.hub.response_latencies.append(elapsed)
                        self.hub.command_completions.append({
                            **{k:v for k,v in pending.items() if k not in ('started','deadline')},
                            **self.hub.frame_metadata(frame),
                            'at_ms': round(time.monotonic()*1000), 'elapsed_ms': elapsed})
            finally:
                self.hub.upload_bytes -= len(text.encode())
                self.hub.capacity.set()

    async def close(self):
        self.closing = True
        self.hub.capacity.set()
        self.task.cancel()
        if self.ws:
            await self.ws.close()
        await asyncio.gather(self.task, return_exceptions=True)

    async def enqueue(self, text):
        size = len(text.encode())
        deadline = time.monotonic() + CAPACITY_WAIT
        while self.input.full() or self.hub.upload_bytes + size > MAX_BYTES:
            self.hub.capacity.clear()
            if self.closing:
                raise BridgeError('extension channel closed during backpressure')
            try:
                remaining = deadline-time.monotonic()
                if remaining <= 0:
                    raise asyncio.TimeoutError()
                await asyncio.wait_for(self.hub.capacity.wait(), remaining)
            except asyncio.TimeoutError:
                await self.close()
                raise BridgeError('extension sink backpressure timeout') from None
        if self.closing or self.hub.channels.get(self.identity) is not self:
            raise BridgeError('extension channel retired')
        self.hub.upload_bytes += size
        self.input.put_nowait(text)

class BrowserBridgeHub:
    def __init__(self, routes, key_provider=read_private_relay_key):
        self.key_provider = key_provider
        self.epoch = uuid.uuid4().hex
        self.client_epoch = None
        self.retired_clients = set()
        self.up_ack = self.down_seq = 0
        self.down_ack = 0
        self.down = deque()
        self.channels = {}
        self.routes = routes
        self.session = None
        self.last_contact = 0
        self.upload_bytes = self.download_bytes = 0
        self.lock = asyncio.Lock()
        self.activity = asyncio.Event()
        self.capacity = asyncio.Event()
        self.uplink = None
        self.uplink_generation = None
        self.retired = False
        self.frame_counts = {}
        self.frame_trace = deque(maxlen=32)
        self.response_latencies = deque(maxlen=32)
        self.command_completions = deque(maxlen=128)
        self.upload_batches = deque(maxlen=32)

    @staticmethod
    def frame_metadata(frame):
        entry = {}
        for name in ('type', 'method'):
            value = frame.get(name)
            if isinstance(value, str) and re.fullmatch(r'[A-Za-z][A-Za-z0-9_.]{0,95}', value):
                entry[name] = value
        if type(frame.get('seq')) is int:
            entry['seq'] = frame['seq']
        if frame.get('type') == 'cdp':
            entry['has_native_child_session'] = bool(frame.get('sessionId'))
        if frame.get('type') == 'error':
            # Whitelisted classifications, never Chrome's potentially private text.
            message = frame.get('message')
            if isinstance(message, str):
                try:
                    structured = json.loads(message)
                except (ValueError, TypeError):
                    structured = None
                if isinstance(structured, dict):
                    if type(structured.get('code')) is int:
                        entry['error_code'] = structured['code']
                    message = structured.get('message')
            entry['error_kind'] = {
                'Browser action expired during uplink loss; not replayed': 'native_delivery_expired',
                'Local browser agent uplink unavailable; action not replayed': 'relay_delivery_unavailable',
                'Debugger is not attached': 'debugger_not_attached',
                'Debugger attachment retired': 'debugger_retired',
                'relay connection was replaced or closed': 'connection_replaced',
                'Session with given id not found.': 'cdp_session_not_found',
                'Session with given id not found': 'cdp_session_not_found',
                'No session with given id': 'cdp_session_not_found',
                'Debugger target identity unavailable': 'native_identity_missing',
                'Inherited debugger identity unavailable': 'inherited_identity_missing',
                'Relay transport retired': 'relay_transport_retired',
                'Debugger cleanup superseded by new attachment': 'debugger_cleanup_superseded',
            }.get(message if isinstance(message, str) else '', 'other')
        return entry

    def note(self, stage, frame):
        """Bounded protocol metadata only; never retain content, params or secrets."""
        self.frame_counts[stage] = self.frame_counts.get(stage, 0) + 1
        if frame.get('type') in ('ping', 'pong', 'cdpEvent'):
            return
        entry = {'stage': stage, 'at_ms': round(time.monotonic()*1000), **self.frame_metadata(frame)}
        self.frame_trace.append(entry)

    def pending_commands(self):
        now = time.monotonic()
        pending = []
        for channel in self.channels.values():
            channel.pending = {seq: command for seq, command in channel.pending.items()
                               if command['deadline'] > now}
            pending.extend({**{k:v for k,v in command.items() if k not in ('started','deadline')},
                            'age_ms':round((now-command['started'])*1000)}
                           for command in channel.pending.values())
        return pending

    def diagnostics(self):
        return {'up_ack': self.up_ack, 'down_seq': self.down_seq, 'down_ack': self.down_ack,
                'uplink_mode': (self.uplink.mode if not self.uplink.retired.is_set() else 'disconnected')
                               if self.uplink else 'exchange',
                'uplink_generation': self.uplink_generation,
                'counts': dict(self.frame_counts), 'frames': list(self.frame_trace),
                'pending': self.pending_commands(), 'response_ms': list(self.response_latencies),
                'completed': list(self.command_completions),
                'upload_batches': list(self.upload_batches),
                'hello_channels': sum(c.hello for c in self.channels.values())}

    def push(self, identity, text, expires, parsed=None):
        if self.retired:
            return
        size = len(text.encode())
        if size > MAX_FRAME or self.download_bytes + size > MAX_BYTES or len(self.down) >= 4096:
            asyncio.create_task(self.close())
            return
        self.down_seq += 1
        self.down.append({'seq': self.down_seq, 'connection': identity, 'op': 'text',
                          'text': text, 'expires': expires, '_size': size, '_parsed': parsed})
        self.download_bytes += size
        self.wake()

    def wake(self):
        self.activity.set()
        if self.uplink is not None:
            self.uplink.activity.set()

    def closed(self, identity, channel):
        if self.retired:
            return
        if len(self.down) >= 4096:
            asyncio.create_task(self.close())
            return
        if self.channels.get(identity) is channel:
            self.channels.pop(identity, None)
            self.down_seq += 1
            self.down.append({'seq': self.down_seq, 'connection': identity, 'op': 'close', '_size': 0})
            self.wake()

    def assert_uplink(self, lease):
        if self.retired or (lease is not None and (lease.retired.is_set() or self.uplink is not lease)):
            raise BridgeError('uplink retired')

    async def receive(self, data, lease=None, claim=True):
        """Commit an ordered upload/ACK transaction; no output/network wait here."""
        if self.retired:
            raise BridgeError('bridge retired')
        # Reset is explicit: a lost server process cannot preserve an upstream WS.
        if data.get('server_epoch') not in (None, self.epoch):
            return {'server_epoch': self.epoch, 'reset': True, 'up_ack': 0, 'events': []}
        epoch = data.get('client_epoch')
        if not isinstance(epoch, str) or len(epoch) != 32:
            raise BridgeError('invalid client epoch')
        async with self.lock:
            if not claim:
                self.assert_uplink(lease)
                if epoch != self.client_epoch:
                    raise BridgeError('client epoch changed on socket')
            if epoch in self.retired_clients:
                raise BridgeError('retired client epoch')
            if self.client_epoch != epoch:
                if self.client_epoch:
                    self.retired_clients.add(self.client_epoch)
                if len(self.retired_clients)>128:
                    await self.close()
                    raise BridgeError('client epoch limit')
                await self.clear()
                self.client_epoch = epoch
                self.up_ack = self.down_seq = self.down_ack = 0
                self.uplink_generation = None
            generation = data.get('uplink_generation')
            if generation is not None and (type(generation) is not int or generation < 1):
                raise BridgeError('invalid uplink generation')
            if self.uplink_generation is not None:
                if generation is None or generation < self.uplink_generation:
                    raise BridgeError('stale uplink generation')
                if generation == self.uplink_generation and self.uplink is not lease:
                    raise BridgeError('uplink generation already claimed')
            if claim:
                if self.uplink is not lease and self.uplink is not None:
                    self.uplink.retired.set()
                self.uplink = lease
                if generation is not None:
                    self.uplink_generation = generation
            elif generation != self.uplink_generation:
                raise BridgeError('uplink generation changed on socket')
            self.last_contact = time.monotonic()
            if self.session is None:
                self.session = ClientSession()
            ack = data.get('down_ack', 0)
            events = data.get('events', [])
            if type(ack) is not int or not self.down_ack <= ack <= self.down_seq or not isinstance(events, list) or len(events) > 128:
                raise BridgeError('invalid sequence')
            if events:
                self.upload_batches.append({'at_ms':round(time.monotonic()*1000),
                    'count':len(events),'bytes':len(json.dumps(events).encode())})
            self.down_ack = ack
            while self.down and self.down[0]['seq'] <= ack:
                self.download_bytes -= self.down.popleft()['_size']
            for event in events:
                sequence = event.get('seq')
                if type(sequence) is not int or sequence < 1:
                    raise BridgeError('invalid sequence')
                if sequence <= self.up_ack:
                    continue
                if sequence != self.up_ack + 1:
                    raise BridgeError('sequence gap')
                await self.accept(event)
                self.up_ack = sequence
            self.wake()
        return None

    async def exchange(self, data, wait=0, lease=None, claim=True):
        reset = await self.receive(data, lease=lease, claim=claim)
        if reset:
            return reset
        if not self.down and wait:
            self.activity.clear()
            # No await between empty check and clear; writer runs on this loop.
            try:
                # A local result can arrive just after the Mac starts this poll.
                # While a real command is outstanding, release that poll promptly
                # so the result can upload; idle transport retains its 2s wait.
                pending_wait = PENDING_POLL_WAIT if self.pending_commands() else 2
                await asyncio.wait_for(self.activity.wait(), min(wait, pending_wait))
            except asyncio.TimeoutError:
                pass
        return await self.snapshot(lease=lease)

    async def snapshot(self, after=None, lease=None):
        async with self.lock:
            self.assert_uplink(lease)
            after = max(self.down_ack, after if after is not None else self.down_ack)
            result = []
            result_bytes = 1024  # envelope/commas, not just unescaped frame payloads
            for event in (e for e in list(self.down) if e['seq'] > after):
                if len(result) >= MAX_BATCH:
                    break
                if event.get('op') == 'text' and event.get('expires', 0) < time.time():
                    parsed = event.get('_parsed') or {}
                    channel = self.channels.get(event['connection'])
                    if type(parsed.get('seq')) is int and channel:
                        await channel.reject(parsed)
                        self.download_bytes -= event['_size']
                        event.update(op='skip', text='', _size=0, _parsed=None)
                    else:
                        # Auth/state frame expiration is not a resumable new session.
                        if channel:
                            asyncio.create_task(channel.close())
                        event.update(op='skip', text='', _parsed=None)
                public = {k: v for k, v in event.items() if not k.startswith('_')}
                size = len(json.dumps(public).encode()) + 1
                if result_bytes + size > MAX_BATCH_BYTES:
                    if result:
                        break
                    # A pathological escaped frame must not block the queue forever.
                    channel = self.channels.get(event['connection'])
                    if channel:
                        asyncio.create_task(channel.close())
                    self.download_bytes -= event['_size']
                    event.update(op='skip', text='', _size=0, _parsed=None)
                    public = {k: v for k, v in event.items() if not k.startswith('_')}
                    size = len(json.dumps(public).encode()) + 1
                result.append(public)
                result_bytes += size
            return {'server_epoch': self.epoch, 'up_ack': self.up_ack, 'events': result}

    async def accept(self, event):
        identity = event.get('connection')
        if not isinstance(identity, str) or len(identity) != 32:
            raise BridgeError('invalid connection')
        operation = event.get('op')
        if operation == 'open':
            port = event.get('port')
            origin = event.get('origin')
            if type(port) is not int or port not in self.routes or origin != 'chrome-extension://kcdjddhmeafeomebliikmbpblkmkfoig':
                raise BridgeError('unconfigured browser port or origin')
            if identity in self.channels or len(self.channels) >= 8:
                raise BridgeError('connection exists or limit reached')
            self.channels[identity] = Channel(self, identity, self.routes[port], origin)
        elif operation == 'text':
            text = event.get('text')
            if not isinstance(text, str) or len(text.encode()) > MAX_FRAME:
                raise BridgeError('invalid frame')
            channel = self.channels.get(identity)
            if channel:
                self.note('extension_received', json.loads(text))
                await channel.enqueue(text)
        elif operation == 'close':
            channel = self.channels.get(identity)
            if channel:
                await channel.close()
        else:
            raise BridgeError('invalid operation')

    async def clear(self):
        await asyncio.gather(*(c.close() for c in list(self.channels.values())), return_exceptions=True)
        self.channels.clear()
        self.down.clear()
        self.upload_bytes = self.download_bytes = 0

    async def close(self):
        self.retired = True
        if self.uplink:
            self.uplink.retired.set()
        self.wake()
        self.capacity.set()
        await self.clear()
        if self.session:
            await self.session.close()
            self.session = None
