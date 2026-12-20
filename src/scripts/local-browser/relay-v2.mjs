// Own protocol implementation; no imports from installed OpenClaw internals.
import { createHash, createHmac, randomBytes, timingSafeEqual } from 'node:crypto';

export const challengePath = '/_openclaw/relay/auth/v2/challenge';
export const completePath = '/_openclaw/relay/auth/v2/complete';
const bindings = { role: 'cdp', transport: 'connection', method: 'SEQUENCE', resource: '/json/version -> /cdp', flow: 'cdp' };
const names = ['keyId', 'instanceId', 'sessionId', 'clientNonce', 'serverNonce', 'issuedAtMs', 'expiresAtMs', 'role', 'transport', 'method', 'resource', 'flow'];
const fail = () => { throw new Error('Invalid relay v2 authentication'); };
const exact = (value, keys) => Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
const canonical = (value, bytes) => typeof value === 'string' && /^[A-Za-z0-9_-]+$/.test(value) && Buffer.from(value, 'base64url').length === bytes && Buffer.from(value, 'base64url').toString('base64url') === value;

// Authentication is flat JSON. Reject duplicate (including escaped) keys before
// JSON.parse can silently discard them. Nested values are never auth fields.
export function parseFlatJSON(text) {
  let at = 0;
  const skip = () => { while (/[\x20\t\r\n]/.test(text[at] ?? '\0')) at++; };
  const take = () => {
    skip();
    const token = /"(?:[^"\\]|\\.)*"|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|true|false|null/y;
    token.lastIndex = at;
    const match = token.exec(text); if (!match) fail();
    at = token.lastIndex; return JSON.parse(match[0]);
  };
  const result = Object.create(null); skip(); if (text[at++] !== '{') fail(); skip();
  if (text[at] !== '}') for (;;) {
    const key = take(); if (typeof key !== 'string' || Object.hasOwn(result, key)) fail();
    skip(); if (text[at++] !== ':') fail(); result[key] = take(); skip();
    if (Object.keys(result).length > 32) fail();
    if (text[at] === '}') break;
    if (text[at++] !== ',') fail();
  }
  at++; skip(); if (at !== text.length) fail(); return result;
}

export function createRelayHandshake(scopedRelayKey) {
  if (typeof scopedRelayKey !== 'string' || !/^[0-9a-f]{64}$/.test(scopedRelayKey)) fail();
  const key = Buffer.from(scopedRelayKey, 'hex');
  const keyId = createHash('sha256').update(key).digest('base64url').slice(0, 22);
  const hello = { v: 2, keyId, clientNonce: randomBytes(32).toString('base64url'), ...bindings };
  let state = 0, challenge, clientProof;
  const proof = (kind, fields, client) => createHmac('sha256', key).update(JSON.stringify([
    'openclaw.browser-relay.auth', 2, kind, ...names.map(name => fields[name]), ...(kind === 'accept' ? [client] : []),
  ])).digest('base64url');
  const verify = (actual, expected) => canonical(actual, 32) && timingSafeEqual(Buffer.from(actual, 'base64url'), Buffer.from(expected, 'base64url'));
  return {
    hello,
    respond(fields, now = Date.now()) {
      const previous = state; state = -1;
      if (previous !== 0 || !exact(fields, ['type', 'v', ...names, 'serverProof']) || fields.type !== 'auth.challenge' || fields.v !== 2 ||
          fields.keyId !== keyId || fields.clientNonce !== hello.clientNonce || !Object.entries(bindings).every(([k, v]) => fields[k] === v) ||
          !canonical(fields.instanceId, 16) || !canonical(fields.sessionId, 16) || !canonical(fields.serverNonce, 32) ||
          !Number.isSafeInteger(fields.issuedAtMs) || !Number.isSafeInteger(fields.expiresAtMs) ||
          fields.expiresAtMs - fields.issuedAtMs !== 10000 || Math.abs(now - fields.issuedAtMs) > 30000 || now >= fields.expiresAtMs ||
          !verify(fields.serverProof, proof('server', fields))) fail();
      challenge = { ...fields }; clientProof = proof('client', fields); state = 1;
      return { v: 2, sessionId: fields.sessionId, clientProof };
    },
    accept(fields, now = Date.now()) {
      const previous = state; state = -1;
      if (previous !== 1 || !exact(fields, ['type', 'v', 'sessionId', 'acceptProof']) || fields.type !== 'auth.ok' || fields.v !== 2 ||
          fields.sessionId !== challenge.sessionId || now >= challenge.expiresAtMs || !verify(fields.acceptProof, proof('accept', challenge, clientProof))) fail();
      state = 2; key.fill(0);
    },
    dispose() { state = -1; key.fill(0); },
  };
}
