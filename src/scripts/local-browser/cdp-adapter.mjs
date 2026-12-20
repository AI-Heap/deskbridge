// Transient transport only: no target selection, action execution, retry, relay
// startup or host configuration. The caller owns browser authority and policy.
import http from 'node:http';
import { randomBytes, timingSafeEqual } from 'node:crypto';
import { createRelayHandshake, parseFlatJSON, challengePath, completePath } from './relay-v2.mjs';

export async function createLocalCdpAdapter({ relayURL, scopedRelayKey, WebSocket, WebSocketServer, signal,
  handshakeMs = 3000, sendMs = 5000, attachMs = 30000, lifetimeMs = 1800000,
  maxFrameBytes = 16 * 1024 * 1024, maxQueueBytes = 32 * 1024 * 1024, maxQueueFrames = 512,
  heartbeatMs = 15000, pongMs = 5000 } = {}) {
  // Exact IPv4 spelling avoids DNS, proxies, URL normalization surprises and
  // redirect-based authority changes. One explicit relay per adapter instance.
  if (typeof relayURL !== 'string' || !/^http:\/\/127\.0\.0\.1:[1-9][0-9]*\/?$/.test(relayURL)) throw new Error('Explicit loopback relay URL required');
  const relay = new URL(relayURL);
  if (!relay.port || Number(relay.port) > 65535) throw new Error('Invalid relay port');
  for (const n of [handshakeMs, sendMs, attachMs, lifetimeMs, maxFrameBytes, maxQueueBytes, maxQueueFrames, heartbeatMs, pongMs]) {
    if (!Number.isSafeInteger(n) || n <= 0) throw new Error('Invalid adapter limit');
  }
  if (maxFrameBytes > maxQueueBytes || !WebSocket || !WebSocketServer) throw new Error('Explicit public ws implementation required');
  signal?.throwIfAborted();
  const auth = createRelayHandshake(scopedRelayKey);
  const agent = new http.Agent({ keepAlive: true, maxSockets: 1, maxFreeSockets: 1 });
  const connect = agent.createConnection.bind(agent);
  let boundSocket, created = false, stopped = false, upstream, downstream, server, wss, attachTimer, lifetimeTimer, heartbeat, awaitingPong;
  let stopReason = 'closed', resolveClosed;
  const closed = new Promise(resolve => { resolveClosed = resolve; });
  const sockets = new Set(), timers = new Set(), cleanups = [];
  // Connection-bound auth MUST NOT transparently migrate to a new TCP socket.
  agent.createConnection = (options, callback) => {
    if (created || stopped) { callback(new Error('Relay connection cannot be replaced')); return; }
    created = true; boundSocket = connect(options, callback); return boundSocket;
  };
  const stop = (reason = 'closed') => {
    if (stopped) return closed;
    stopped = true; stopReason = reason;
    clearTimeout(attachTimer); clearTimeout(lifetimeTimer); clearInterval(heartbeat); clearTimeout(awaitingPong);
    for (const timer of timers) clearTimeout(timer); timers.clear();
    for (const cleanup of cleanups) cleanup();
    signal?.removeEventListener('abort', aborted);
    auth.dispose();
    // Abort, not graceful-drain: an uncertain command must never be sent later.
    upstream?.terminate(); downstream?.terminate(); boundSocket?.destroy(); agent.destroy();
    for (const socket of sockets) socket.destroy();
    wss?.close();
    if (server?.listening) server.close(() => resolveClosed(stopReason));
    else resolveClosed(stopReason);
    return closed;
  };
  const aborted = () => { void stop('cancelled'); };
  signal?.addEventListener('abort', aborted, { once: true });

  // No automatic retry, redirects, cookies or credentials. A request deadline
  // destroys the connection even if a callback never arrives.
  const request = (method, path, value) => new Promise((resolve, reject) => {
    if (stopped) { reject(new Error('Adapter closed')); return; }
    const body = value === undefined ? undefined : JSON.stringify(value);
    let settled = false, size = 0; const chunks = [];
    const done = (error, data) => {
      if (settled) return; settled = true; clearTimeout(timer); timers.delete(timer);
      error ? reject(error) : resolve(data);
    };
    const req = http.request({ hostname: '127.0.0.1', port: relay.port, path, method, agent,
      headers: body ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) } : {},
    }, res => {
      if (res.socket !== boundSocket || res.statusCode !== 200) { req.destroy(new Error('Relay HTTP sequence rejected')); return; }
      res.on('data', data => { size += data.length; if (size > 16384) req.destroy(new Error('Relay metadata too large')); else chunks.push(data); });
      res.on('aborted', () => done(new Error('Relay HTTP response aborted')));
      res.on('error', error => done(error));
      res.on('end', () => {
        try { done(null, parseFlatJSON(Buffer.concat(chunks).toString('utf8'))); } catch { done(new Error('Invalid relay metadata')); }
      });
    });
    const timer = setTimeout(() => { req.destroy(new Error('Relay HTTP deadline exceeded')); }, handshakeMs); timers.add(timer);
    req.on('socket', socket => { if (socket !== boundSocket) req.destroy(new Error('Relay TCP binding changed')); });
    req.on('error', error => done(error)); req.end(body);
  });

  const pipes = [];
  // FIFO including the in-flight send. Pause reads before a bounded queue fills;
  // any overflow fails the entire adapter, never drops/replays an individual CDP frame.
  function pipe(source, target) {
    const queue = []; let bytes = 0, sending = false;
    cleanups.push(() => { queue.length = 0; bytes = 0; });
    const pump = () => {
      if (stopped || sending || !queue.length) return;
      const dest = target(); if (!dest) return;
      if (dest.readyState !== WebSocket.OPEN) { void stop('peer-not-open'); return; }
      sending = true;
      const frame = queue[0]; let settled = false;
      const timer = setTimeout(() => finish(new Error('send timeout')), sendMs); timers.add(timer);
      const finish = error => {
        if (settled) return; settled = true; clearTimeout(timer); timers.delete(timer);
        if (stopped) return;
        if (error) { void stop('send-failed'); return; }
        queue.shift(); bytes -= frame.data.length; sending = false;
        if (queue.length < 64 && bytes < maxQueueBytes / 4) source.resume();
        pump();
      };
      try { dest.send(frame.data, { binary: frame.binary }, finish); } catch (error) { finish(error); }
    };
    source.on('message', (raw, binary) => {
      if (stopped) return;
      const data = Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
      if (data.length > maxFrameBytes || queue.length >= maxQueueFrames || bytes + data.length > maxQueueBytes) { void stop('buffer-limit'); return; }
      queue.push({ data, binary }); bytes += data.length;
      if (queue.length >= 128 || bytes >= maxQueueBytes / 2) source.pause();
      pump();
    });
    source.on('error', () => { void stop('peer-error'); });
    source.on('close', () => { void stop('peer-closed'); });
    pipes.push(pump);
  }

  try {
    const challenge = await request('POST', challengePath, auth.hello);
    auth.accept(await request('POST', completePath, auth.respond(challenge)));
    const version = await request('GET', '/json/version');
    const expected = `ws://127.0.0.1:${relay.port}/cdp`;
    if (version.webSocketDebuggerUrl !== expected) throw new Error('Relay CDP resource changed');
    if (stopped) throw new Error('Adapter closed');
    // Yield between ws messages so one large TCP read cannot starve send
    // callbacks and exhaust a healthy bounded queue during cold initialization.
    upstream = new WebSocket(expected, { agent, followRedirects: false, perMessageDeflate: false, allowSynchronousEvents: false, maxPayload: maxFrameBytes, handshakeTimeout: handshakeMs });
    pipe(upstream, () => downstream);
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => { reject(new Error('Relay WebSocket deadline exceeded')); }, handshakeMs); timers.add(timer);
      const finish = error => { clearTimeout(timer); timers.delete(timer); error ? reject(error) : resolve(); };
      upstream.once('upgrade', res => { if (res.socket !== boundSocket) { void stop('tcp-binding-changed'); } });
      upstream.once('open', () => finish(stopped ? new Error('Adapter closed') : null));
      upstream.once('error', () => finish(new Error('Relay WebSocket failed')));
      upstream.once('close', () => finish(new Error('Relay WebSocket closed')));
    });
    agent.destroy(); // upgraded socket is detached from the Agent's free list
    const secret = randomBytes(32).toString('base64url');
    const headers = Object.freeze({ 'X-@@stem@@-Local-CDP': secret });
    let port, claimed = false;
    const authorized = req => {
      const supplied = req.headers['x-@@lower@@-local-cdp'];
      return !stopped && req.socket.remoteAddress === '127.0.0.1' && req.headers.host === `127.0.0.1:${port}` &&
        !req.headers.origin && typeof supplied === 'string' && /^[A-Za-z0-9_-]{43}$/.test(supplied) &&
        timingSafeEqual(Buffer.from(supplied), Buffer.from(secret));
    };
    server = http.createServer((req, res) => {
      if (!authorized(req)) { res.writeHead(403, { Connection: 'close' }); res.end(); return; }
      if (req.method !== 'GET' || !['/json/version', '/json/version/'].includes(req.url)) { res.writeHead(404); res.end(); return; }
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify({ ...version, webSocketDebuggerUrl: `ws://127.0.0.1:${port}/cdp` }));
    });
    server.requestTimeout = handshakeMs; server.headersTimeout = handshakeMs; server.timeout = handshakeMs;
    server.maxConnections = 8;
    server.on('connection', socket => { sockets.add(socket); socket.on('close', () => sockets.delete(socket)); });
    server.on('error', () => { void stop('listener-error'); });
    wss = new WebSocketServer({ noServer: true, perMessageDeflate: false, allowSynchronousEvents: false, maxPayload: maxFrameBytes });
    server.on('upgrade', (req, socket, head) => {
      if (!authorized(req) || req.method !== 'GET' || req.url !== '/cdp' || claimed || req.headers['sec-websocket-protocol']) {
        socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n'); return;
      }
      claimed = true;
      wss.handleUpgrade(req, socket, head, ws => {
        downstream = ws; socket.setTimeout(0); clearTimeout(attachTimer);
        pipe(downstream, () => upstream); for (const pump of pipes) pump();
      });
    });
    await new Promise((resolve, reject) => {
      server.once('error', reject); server.listen(0, '127.0.0.1', resolve);
    });
    if (stopped) { server.close(); throw new Error('Adapter closed'); }
    port = server.address().port;
    attachTimer = setTimeout(() => { void stop('attach-timeout'); }, attachMs);
    lifetimeTimer = setTimeout(() => { void stop('lifetime-expired'); }, lifetimeMs);
    upstream.on('pong', () => { clearTimeout(awaitingPong); awaitingPong = undefined; });
    heartbeat = setInterval(() => {
      if (stopped || awaitingPong) return;
      awaitingPong = setTimeout(() => { void stop('heartbeat-expired'); }, pongMs);
      try { upstream.ping(); } catch { void stop('heartbeat-failed'); }
    }, heartbeatMs);
    signal?.throwIfAborted();
    return Object.freeze({ endpointURL: `ws://127.0.0.1:${port}/cdp`, httpURL: `http://127.0.0.1:${port}`, headers, closed,
      close: () => stop('closed') });
  } catch (error) {
    await stop('setup-failed'); throw error;
  } finally { auth.dispose(); }
}
