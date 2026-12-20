import {test} from 'node:test';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import {command,plan,backoff} from '../../browser-extension/protocol.js';
const sample=JSON.parse(fs.readFileSync('docs/examples/iana-browser-plan.json'));
test('stable public extension identity and no external transport entrypoints',()=>{
 const m=JSON.parse(fs.readFileSync('browser-extension/manifest.json'));const expected=JSON.parse(fs.readFileSync('browser-extension/identity.json'));
 const hash=createHash('sha256').update(Buffer.from(m.key,'base64')).digest('hex').slice(0,32);
 assert.equal([...hash].map(c=>String.fromCharCode(97+parseInt(c,16))).join(''),expected.extensionId);
 assert.equal(m.externally_connectable,undefined);assert.equal(m.update_url,undefined);
 assert.deepEqual(m.permissions.sort(),['alarms','debugger','nativeMessaging','storage','tabs'].sort());
});
test('whole public plan exact HTTPS boundary',()=>{
 assert.equal(plan(sample),sample);
 assert.throws(()=>plan({...sample,timeoutMs:120001}));
 assert.throws(()=>plan({...sample,allowedOrigins:['https://www.iana.org/']}));
 assert.throws(()=>plan({...sample,steps:[{op:'open',url:'https://attacker.invalid/'},sample.steps.at(-1)]}));
 assert.throws(()=>plan({...sample,steps:[{op:'open',url:'https://user:secret@www.iana.org/domains'},sample.steps.at(-1)]}));
 assert.throws(()=>plan({...sample,steps:[sample.steps[0],{op:'type',url:'https://www.iana.org/'}]}));
});
test('bounded command schema and reconnect jitter without business replay',()=>{
 assert.equal(command({v:1,id:'same-id-1',op:'goal',plan:sample}).id,'same-id-1');
 assert.throws(()=>command({v:1,id:'',op:'goal'}));assert.throws(()=>command({v:1,id:'a',op:'eval'}));
 for(let i=0;i<20;i++){assert(backoff(i,()=>0)>=400);assert(backoff(i,()=>1)<=36000)}
});
