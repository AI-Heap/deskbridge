// Run on a host with Node and the official OpenClaw package; never installs a Mac runtime.
// Input is generated only by browser_bootstrap_smoke.swift using its public fixture token.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [fixturePath, officialPackage] = process.argv.slice(2);
assert(fixturePath && officialPackage, "Usage: node tests/browser_auth_interop.mjs PUBLIC_FIXTURE OFFICIAL_PACKAGE");
const fixture = JSON.parse(await readFile(fixturePath, "utf8"));
assert.equal(fixture.fixtureOnly, true);
const modules = resolve(officialPackage, "dist/extensions/browser/chrome-extension/modules");
const { createExtensionRelayAuthClient } = await import(pathToFileURL(`${modules}/relay-auth-v2.js`));
const { computeRelayAuthProof } = await import(pathToFileURL(`${modules}/relay-auth-v2-crypto.js`));
const makeClient = () => createExtensionRelayAuthClient({
  token: fixture.token, relayUrl: fixture.relayUrl,
  clientNonce: fixture.challenge.clientNonce, now: () => fixture.challenge.issuedAtMs,
});
const client = await makeClient();
client.start();
await client.acceptChallenge(fixture.challenge);
await client.acceptOk(fixture.accepted);
assert.equal(client.authenticated, true, "Swift-produced handshake must pass the actual official client");

// The former 15-second lifetime is rejected even with a valid matching proof.
const regression = await makeClient();
regression.start();
const invalid = { ...fixture.challenge, expiresAtMs: fixture.challenge.issuedAtMs + 15_000 };
invalid.serverProof = await computeRelayAuthProof(fixture.token, "server", invalid);
await assert.rejects(regression.acceptChallenge(invalid), /expired or outside the allowed clock skew/);
console.log("PASS official JS client authenticates Swift challenge/accept; former 15s lifetime is rejected (public fixture only)");
