import {test} from 'node:test';
import assert from 'node:assert/strict';
import {IDBFactory, IDBObjectStore} from 'fake-indexeddb';
import {createJournal} from '../../browser-extension/journal.js';
const clone = x => structuredClone(x);
function fixture(legacy = {}) {
  const data = {journal:clone(legacy)}, factory = new IDBFactory();
  const storage = {get:async()=>clone(data), set:async value=>Object.assign(data,clone(value))};
  const options = {factory, storage};
  return {data, factory, options, ledger:createJournal(options)};
}
const allowed = () => null;
const retired = {ok:false,error:'receipt_retired',unknownOutcome:true};
test('full legacy ledger migrates atomically, keeps backup and IDs, accepts beyond 10000', async()=>{
  const old = Object.fromEntries(Array.from({length:10000},(_,i)=>['old-'+i,
    {hash:'hash-'+i,acceptedAt:i,state:i===9999?'running':'finished',...(i===9999?{}:{result:{ok:true,value:i}})}]));
  const f = fixture(old);
  assert.equal(await f.ledger.accept('new', 'new-hash', allowed), null);
  assert.deepEqual(f.data.journal, old, 'migration never deletes or edits legacy recovery copy');
  assert.deepEqual(await f.ledger.status(), {schema:2,entries:10001,cachedReceipts:64,legacyCount:10000});
  assert.deepEqual(await f.ledger.accept('old-0','hash-0',()=>assert.fail('duplicate effect')),retired);
  assert.equal((await f.ledger.accept('old-9999','hash-9999',allowed)).error,'outcome_unknown');
  assert.equal((await f.ledger.accept('old-0','changed',allowed)).error,'id_conflict');
  await f.ledger.finish('new','new-hash',{ok:true,proof:'saved'});
  const reopened = createJournal(f.options);
  assert.deepEqual(await reopened.accept('new','new-hash',allowed),{ok:true,proof:'saved'});
  for(let i=0;i<70;i++) {await reopened.accept('after-'+i,'h',allowed);await reopened.finish('after-'+i,'h',{ok:true});}
  assert.deepEqual(await reopened.status(),{schema:2,entries:10071,cachedReceipts:64,legacyCount:10000});
  assert.deepEqual(await reopened.accept('new','new-hash',allowed),retired);
});
test('acceptance aborts fail closed, running crash remains unknown, large bodies retire', async()=>{
  const f=fixture();await f.ledger.status();
  const original=IDBObjectStore.prototype.add;
  IDBObjectStore.prototype.add=function(value){const r=original.call(this,value);if(value.id==='quota')this.transaction.abort();return r;};
  try {await assert.rejects(f.ledger.accept('quota','h',allowed));}
  finally {IDBObjectStore.prototype.add=original;}
  assert.equal((await f.ledger.status()).entries,0);
  assert.equal(await f.ledger.accept('accepted','h',allowed),null);
  const restarted=createJournal(f.options);
  assert.equal((await restarted.accept('accepted','h',allowed)).error,'outcome_unknown');
  await restarted.finish('accepted','h',{ok:true,body:'x'.repeat(16001)});
  assert.deepEqual(await restarted.accept('accepted','h',allowed),retired);
  assert.equal((await restarted.status()).cachedReceipts,0);
  assert.equal((await restarted.accept('blocked','h',()=>({ok:false,error:'paused'}))).error,'paused');
  assert.equal((await restarted.status()).entries,1);
});
test('interrupted migration rolls back every record; retry imports all; missing DB never replays',async()=>{
  const f=fixture({first:{hash:'a',acceptedAt:1,state:'running'},second:{hash:'b',acceptedAt:2,state:'running'}});
  const original=IDBObjectStore.prototype.add;
  IDBObjectStore.prototype.add=function(value){const r=original.call(this,value);if(value.id==='second')this.transaction.abort();return r;};
  try {await assert.rejects(f.ledger.accept('new','h',allowed));}
  finally {IDBObjectStore.prototype.add=original;}
  assert.equal(f.data.commandJournalV2,undefined);
  assert.equal((await f.ledger.status()).entries,2);
  assert.equal((await f.ledger.accept('first','a',allowed)).error,'outcome_unknown');
  await assert.rejects(createJournal({...f.options,factory:new IDBFactory()}).accept('new','h',allowed),/journal_missing/);
});
