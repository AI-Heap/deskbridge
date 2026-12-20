// Project-only synthetic relay: official pure v2 authority, no daemon/config/key
// discovery, Chrome, Gateway or node. Existing ws/Playwright packages are read-only.
import assert from 'node:assert/strict';
import http from 'node:http';
import { createRequire } from 'node:module';
import { readdir } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import { resolve } from 'node:path';
import { once } from 'node:events';
import { createLocalCdpAdapter } from '../scripts/local-browser/cdp-adapter.mjs';
import { parseFlatJSON } from '../scripts/local-browser/relay-v2.mjs';
import { temporaryInventoryError } from '../scripts/local-browser/goal.mjs';

const packagePath = resolve(process.argv[2] ?? '');
assert(process.argv[2], 'Usage: node tests/local_browser_adapter.mjs EXISTING_OFFICIAL_PACKAGE');
const require = createRequire(`${packagePath}/package.json`);
const { WebSocket, WebSocketServer } = require(`${packagePath}/node_modules/ws/index.js`);
const { chromium } = require('playwright-core');
const authFile = (await readdir(`${packagePath}/dist`)).find(name => /^auth-v2-[^.]+\.mjs$/.test(name));
assert(authFile, 'Official v2 authority missing');
const official = await import(pathToFileURL(`${packagePath}/dist/${authFile}`));
const find = name => Object.values(official).find(value => typeof value === 'function' && value.name === name);
const authorityFor = find('getBrowserRelayAuthV2Authority'), invalidate = find('invalidateBrowserRelayAuthV2Authority');
const sign = find('createRelayProof');
assert(authorityFor && invalidate && sign, 'Official pure v2 fixture exports unavailable');
const key = '73'.repeat(32); // Deliberately public fixture key; not read from the host.
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const bounded = (promise, ms = 2000) => {
  let timer; return Promise.race([promise, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('Fixture deadline')), ms); })]).finally(() => clearTimeout(timer));
};
async function fixture(mode = 'normal') {
  const authority = authorityFor(key), states = new Map(), sockets = new Set(), peers = new Set();
  const stats = { connections: 0, proofs: 0, upgrades: 0, frames: [] };
  const wss = new WebSocketServer({ noServer: true, perMessageDeflate: false });
  const server = http.createServer(async (req, res) => {
    try {
      let body = ''; for await (const chunk of req) body += chunk;
      const respond = data => { res.writeHead(200, { 'Content-Type': 'application/json' }); res.end(typeof data === 'string' ? data : JSON.stringify(data)); };
      const state = states.get(req.socket);
      if (req.url.endsWith('/challenge')) {
        const hello = JSON.parse(body);
        assert.equal(state, undefined); assert.equal(hello.flow, 'cdp');
        assert(authority.registerPendingConnection(req.socket, () => req.socket.destroy(), 'loopback'));
        req.socket.on('close', () => authority.releaseConnection(req.socket));
        const fields = { role: hello.role, transport: hello.transport, method: hello.method, resource: hello.resource, flow: hello.flow };
        const challenge = authority.issueChallenge(req.socket, { type: 'auth.hello', v: 2, keyId: hello.keyId, clientNonce: hello.clientNonce }, fields);
        states.set(req.socket, 'challenge');
        if (mode === 'role') challenge.role = 'extension';
        if (mode === 'resource') challenge.resource = '/json/list';
        if (mode === 'nonce') challenge.clientNonce = 'AA'.repeat(22);
        if (mode === 'expired') { challenge.issuedAtMs -= 20000; challenge.expiresAtMs -= 20000; }
        if (mode !== 'normal') challenge.serverProof = sign(key, 'server', challenge);
        if (mode === 'proof') challenge.serverProof = 'A'.repeat(43);
        if (mode === 'duplicate') { respond(JSON.stringify(challenge).replace('{', '{"v":2,')); return; }
        if (mode === 'silent') return;
        respond(challenge);
        if (mode === 'replace-tcp') res.once('finish', () => req.socket.destroy());
      } else if (req.url.endsWith('/complete')) {
        assert.equal(state, 'challenge'); stats.proofs++;
        const ok = authority.completeChallenge(req.socket, { type: 'auth.response', ...JSON.parse(body) }); assert(ok);
        states.set(req.socket, 'accept');
        if (mode === 'accept') ok.ok.acceptProof = 'A'.repeat(43);
        respond(ok.ok);
      } else if (req.url === '/json/version') {
        assert.equal(state, 'accept'); states.set(req.socket, 'version');
        respond({ Browser: 'Chrome/123.0', 'Protocol-Version': '1.3', 'User-Agent': 'fixture',
          webSocketDebuggerUrl: mode === 'redirect' ? 'ws://attacker.invalid/cdp' : `ws://127.0.0.1:${server.address().port}/cdp` });
      } else { res.writeHead(404); res.end(); }
    } catch { res.writeHead(400); res.end(); }
  });
  server.on('connection', socket => { stats.connections++; sockets.add(socket); socket.on('close', () => sockets.delete(socket)); });
  server.on('upgrade', (req, socket, head) => {
    assert.equal(states.get(socket), 'version', 'Upgrade must use proved TCP connection');
    assert.equal(req.url, '/cdp'); stats.upgrades++;
    wss.handleUpgrade(req, socket, head, ws => {
      peers.add(ws); ws.on('close', () => peers.delete(ws));
      ws.on('message', (data, binary) => {
        stats.frames.push(Buffer.from(data));
        const msg = JSON.parse(data.toString());
        if (msg.method === 'Target.getTargets' && msg.params?.fixtureInventoryError) {
          ws.send(JSON.stringify({id:msg.id,sessionId:msg.sessionId,error:{code:-32002,message:'Target identities are unavailable'}}));
          return;
        }
        const result = msg.method === 'Browser.getVersion' ? { product: 'Chrome/123.0', revision: 'fixture', userAgent: 'fixture', jsVersion: '1', protocolVersion: '1.3' }
          : msg.method === 'Target.getBrowserContexts' ? { browserContextIds: [] }
          : msg.method === 'Target.attachToBrowserTarget' ? {sessionId:'fixture-browser-session'} : { fixture: msg.params ?? {} };
        ws.send(JSON.stringify({ id: msg.id, ...(msg.sessionId ? { sessionId: msg.sessionId } : {}), result }));
        if (msg.method === 'Fixture.burst') for (let n = 0; n < 1536; n++) ws.send(JSON.stringify({ method: 'Fixture.event', params: { n } }));
      });
      ws.on('error', () => {});
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return { relayURL: `http://127.0.0.1:${server.address().port}`, stats, peers, sockets,
    async close() { for (const ws of peers) ws.terminate(); for (const socket of sockets) socket.destroy(); wss.close(); await new Promise(resolve => server.close(resolve)); invalidate(); } };
}
async function run(name, action) { await action(); console.log(`PASS ${name}`); }
const options = fixture => ({ relayURL: fixture.relayURL, scopedRelayKey: key, WebSocket, WebSocketServer });
async function client(adapter) {
  const ws = new WebSocket(adapter.endpointURL, { headers: adapter.headers });
  ws.on('error', () => {}); await bounded(once(ws, 'open')); return ws;
}

await run('strict auth parser + loopback-only admission', async () => {
  for (const raw of ['{"v":2,"v":2}', '{"v":2,"\\u0076":2}', '{"v":{}}', '{"v":2}x']) assert.throws(() => parseFlatJSON(raw));
  for (const relayURL of ['http://localhost:1', 'http://127.1:1', 'http://127.0.0.1:1/path', 'http://user@127.0.0.1:1', 'https://127.0.0.1:1']) await assert.rejects(createLocalCdpAdapter({ relayURL, scopedRelayKey: key, WebSocket, WebSocketServer }));
});
for (const mode of ['role', 'resource', 'nonce', 'expired', 'proof', 'duplicate', 'accept', 'replace-tcp', 'redirect', 'silent']) await run(`v2 fail-closed ${mode}`, async () => {
  const f = await fixture(mode);
  try {
    await assert.rejects(bounded(createLocalCdpAdapter({ ...options(f), handshakeMs: 80 })));
    assert.equal(f.stats.upgrades, 0); assert.equal(f.stats.connections, 1);
    if (['role', 'resource', 'nonce', 'expired', 'proof', 'duplicate', 'silent'].includes(mode)) assert.equal(f.stats.proofs, 0);
  } finally { await f.close(); }
});
await run('authenticated ingress + full ordered CDP + physical close, no reconnect', async () => {
  const f = await fixture(); let adapter, ws;
  try {
    adapter = await createLocalCdpAdapter(options(f));
    assert.equal((await fetch(`${adapter.httpURL}/json/version`)).status, 403);
    assert.equal((await fetch(`${adapter.httpURL}/json/version`, { headers: { 'X-@@stem@@-Local-CDP': 'é'.repeat(43) } })).status, 403);
    assert.equal((await fetch(`${adapter.httpURL}/json/version`, { headers: { ...adapter.headers, Origin: 'https://attacker.invalid' } })).status, 403);
    const version = await (await fetch(`${adapter.httpURL}/json/version`, { headers: adapter.headers })).json();
    assert.equal(version.webSocketDebuggerUrl, adapter.endpointURL);
    const denied = new WebSocket(adapter.endpointURL); denied.on('error', () => {});
    await bounded(new Promise(resolve => denied.once('close', resolve))); assert.equal(f.stats.frames.length, 0);
    ws = await client(adapter);
    const frames = []; ws.on('message', data => frames.push(JSON.parse(data.toString())));
    const raw = '{"id":41,"method":"Fixture.burst","sessionId":"actual-session","params":{"untouched":"value"}}';
    ws.send(raw);
    for (let n = 0; n < 200 && frames.length < 1537; n++) await sleep(5);
    assert.equal(frames.length, 1537); assert.deepEqual(frames.slice(1).map(frame => frame.params.n), Array.from({ length: 1536 }, (_, n) => n));
    assert.equal(f.stats.frames[0].toString(), raw); assert.equal(frames[0].sessionId, 'actual-session');
    const second = new WebSocket(adapter.endpointURL, { headers: adapter.headers }); second.on('error', () => {});
    await bounded(new Promise(resolve => second.once('close', resolve)));
    await bounded(adapter.close());
    for (let n = 0; n < 50 && f.sockets.size; n++) await sleep(5);
    assert.equal(f.sockets.size, 0); assert.equal(f.stats.upgrades, 1); assert.equal(f.stats.connections, 1);
    await assert.rejects(fetch(`${adapter.httpURL}/json/version`, { headers: adapter.headers }));
  } finally { await adapter?.close(); ws?.terminate(); await f.close(); }
});
await run('public Playwright connectOverCDP accepts protected endpoint', async () => {
  const f = await fixture(); let adapter, browser;
  try {
    adapter = await createLocalCdpAdapter(options(f));
    browser = await chromium.connectOverCDP(adapter.endpointURL, { headers: adapter.headers, timeout: 1500 });
    assert.equal(browser.contexts().length, 1); assert.equal(browser.contexts()[0].pages().length, 0);
    const session=await browser.newBrowserCDPSession();
    await assert.rejects(session.send('Target.getTargets',{fixtureInventoryError:true}),error=>{
      assert(temporaryInventoryError(error),'Actual public Playwright error must match inventory recovery');
      return true;
    });
    await session.detach();
    await browser.close(); await bounded(adapter.closed);
    assert(f.stats.frames.some(data => JSON.parse(data).method === 'Browser.getVersion'));
  } finally { await browser?.close().catch(() => {}); await adapter?.close(); await f.close(); }
});
for (const mode of ['deadline', 'cancel', 'buffer']) await run(`missing send callback: ${mode}, late completion, no replay`, async () => {
  const f = await fixture(), abort = new AbortController(); let adapter, ws, late;
  class MissingCallback extends WebSocket {
    send(data, options, callback) { late = callback; super.send(data, options, () => {}); }
  }
  try {
    adapter = await createLocalCdpAdapter({ ...options(f), WebSocket: MissingCallback, sendMs: 60, signal: abort.signal,
      maxQueueFrames: mode === 'buffer' ? 2 : 512 });
    ws = await client(adapter);
    ws.send('{"id":1,"method":"Fixture.action"}');
    for (let n = 0; n < 50 && !late; n++) await sleep(1);
    assert(late);
    if (mode === 'cancel') abort.abort();
    if (mode === 'buffer') { ws.send('{"id":2,"method":"Fixture.action"}'); ws.send('{"id":3,"method":"Fixture.action"}'); }
    const reason = await bounded(adapter.closed);
    assert.equal(reason, mode === 'cancel' ? 'cancelled' : mode === 'buffer' ? 'buffer-limit' : 'send-failed');
    late(); late(new Error('late')); await sleep(10);
    assert.equal(f.stats.frames.length, 1); assert.equal(f.stats.upgrades, 1); assert.equal(f.stats.connections, 1);
  } finally { await adapter?.close(); ws?.terminate(); await f.close(); }
});
console.log('PASS local CDP adapter synthetic checks; no real relay/browser or owner state touched');
