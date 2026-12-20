import {test} from 'node:test';
import {IDBFactory, IDBObjectStore} from 'fake-indexeddb';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import {setTimeout as tick} from 'node:timers/promises';
const sample=JSON.parse(fs.readFileSync('docs/examples/iana-browser-plan.json'));
class Event {callbacks=[];addListener(f){this.callbacks.push(f)}emit(value){for(const f of this.callbacks)f(value)}}
const clone=x=>JSON.parse(JSON.stringify(x));
const sleep=()=>tick(1);
async function until(f){for(let i=0;i<200;i++){if(await f())return;await sleep()}throw Error('test_wait')}

test('durable duplicate, conflict, disconnected in-flight, and recovered unknown never replay',async()=>{
 const data={},ports=[],timers=[];let creates=0,removes=0,url='about:blank',resolveNavigation,holdId,releaseAcceptance;
 const factory=new IDBFactory();globalThis.indexedDB=factory;
 const db=await new Promise((resolve,reject)=>{const r=factory.open('@@lower@@-command-journal',1);r.onupgradeneeded=()=>{const store=r.result.createObjectStore('commands',{keyPath:'id'});store.createIndex('cachedAt','cachedAt');r.result.createObjectStore('meta')};r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(r.error)});
 const record=id=>new Promise((resolve,reject)=>{const r=db.transaction('commands').objectStore('commands').get(id);r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(r.error)});
 const save=value=>new Promise((resolve,reject)=>{const tx=db.transaction('commands','readwrite');tx.objectStore('commands').put(value);tx.oncomplete=resolve;tx.onabort=()=>reject(tx.error)});
 const oldAdd=IDBObjectStore.prototype.add;IDBObjectStore.prototype.add=function(v){const r=oldAdd.call(this,v);if(v.id===holdId){holdId=null;const tx=this.transaction,complete=tx.oncomplete;tx.oncomplete=event=>{releaseAcceptance=()=>complete(event)}}return r};
 const oldSet=globalThis.setTimeout,oldClear=globalThis.clearTimeout;
 globalThis.setTimeout=(f,ms)=>{timers.push(f);return timers.length};globalThis.clearTimeout=()=>{};
 globalThis.chrome={
  storage:{local:{get:async()=>clone(data),set:async v=>{
   Object.assign(data,clone(v));
  }}},
  runtime:{getManifest:()=>({version:'1.0.0'}),onMessage:new Event(),connectNative(){const p={onMessage:new Event(),onDisconnect:new Event(),sent:[],closed:false,postMessage(v){if(this.closed)throw Error('closed');this.sent.push(clone(v))},disconnect(){this.closed=true}};ports.push(p);return p}},
  action:{setBadgeText:async()=>{}},alarms:{create:async()=>{},onAlarm:new Event()},
  tabs:{query:async()=>[{id:1}],create:async()=>({id:++creates+10}),remove:async()=>{removes++}},
  debugger:{attach:async()=>{},detach:async()=>{},sendCommand:async(_t,method,params)=>{
   if(method==='Page.navigate'){url=params.url;if(resolveNavigation===null)await new Promise(r=>{resolveNavigation=r});return {}}
   if(method==='Runtime.evaluate'){
    if(params.expression.includes('state:document.readyState'))return {result:{value:{url,state:'complete'}}};
    if(params.expression.includes('e.click()')){url='https://www.iana.org/domains';return {result:{value:{ok:true}}}}
    return {result:{value:true}};
   }return {};
  }}
 };
 try{
  await import('../../browser-extension/background.js?test-one');await until(()=>ports.length===1);
  let p=ports[0];p.onMessage.emit({v:1,type:'welcome',browser:'chrome'});
  const c={v:1,type:'command',id:'same-id',op:'goal',plan:sample};p.onMessage.emit(c);
  await until(()=>p.sent.some(x=>x.type==='result'));assert.equal(creates,1);assert.equal(removes,1);
  const result=clone(p.sent.find(x=>x.type==='result').result);assert.equal(result.ok,true);
  p.onMessage.emit(c);await until(()=>p.sent.filter(x=>x.type==='result').length===2);
  assert.deepEqual(p.sent.filter(x=>x.type==='result')[1].result,result);assert.equal(creates,1);
  p.onMessage.emit({...c,plan:{...sample,timeoutMs:59000}});await until(()=>p.sent.filter(x=>x.type==='result').length===3);
  assert.equal(p.sent.at(-1).result.error,'id_conflict');assert.equal(creates,1);
  resolveNavigation=null;p.onMessage.emit({...c,id:'lost-authority'});await until(()=>typeof resolveNavigation==='function');
  p.onDisconnect.emit();resolveNavigation();await until(async()=>(await record('lost-authority'))?.state==='finished');
  assert.equal((await record('lost-authority')).result.unknownOutcome,true);assert.equal(removes,1,'no late cleanup after disconnect');
  // New worker/process with the same private local journal: finished receipt is returned, not executed.
  chrome.alarms.onAlarm.callbacks=[];chrome.runtime.onMessage.callbacks=[];
  await import('../../browser-extension/background.js?test-two');await until(()=>ports.length===2);
  p=ports[1];p.onMessage.emit({v:1,type:'welcome',browser:'chrome'});p.onMessage.emit(c);
  await until(()=>p.sent.some(x=>x.type==='result'));assert.deepEqual(p.sent.at(-1).result,result);assert.equal(creates,2);
  // Simulate a crash after acceptance but before a receipt. An unknown remains unknown.
  const crash={...await record('same-id'),id:'crash',state:'running'};delete crash.result;delete crash.cachedAt;await save(crash);
  p.onMessage.emit({...c,id:'crash'});await until(()=>p.sent.filter(x=>x.type==='result').length===2);
  assert.equal(p.sent.at(-1).result.error,'outcome_unknown');assert.equal(creates,2);
  // Stop/cancel while durable acceptance is pending must fence the not-yet-started action.
  holdId='acceptance-cancel';p.onMessage.emit({...c,id:holdId});await until(()=>typeof releaseAcceptance==='function');
  p.onMessage.emit({v:1,type:'cancel',id:'acceptance-cancel'});releaseAcceptance();
  await until(async()=>(await record('acceptance-cancel'))?.state==='finished');
  assert.equal(creates,2);assert.equal((await record('acceptance-cancel')).result.unknownOutcome,true);
  releaseAcceptance=null;holdId='acceptance-disconnect';p.onMessage.emit({...c,id:holdId});await until(()=>typeof releaseAcceptance==='function');
  p.onDisconnect.emit();releaseAcceptance();await until(async()=>(await record('acceptance-disconnect'))?.state==='finished');
  assert.equal(creates,2);assert.equal((await record('acceptance-disconnect')).result.unknownOutcome,true);
  timers.at(-1)();await until(()=>ports.length===3);p=ports[2];p.onMessage.emit({v:1,type:'welcome',browser:'chrome'});
  const originalNow=Date.now;Date.now=()=>originalNow()+50_000;
  try{chrome.alarms.onAlarm.emit();}finally{Date.now=originalNow;}
  assert.equal(p.closed,true,'watchdog locally disconnects the native port');
  let state;chrome.runtime.onMessage.callbacks[0]({op:'status'},null,x=>{state=x});await until(()=>state);
  assert.equal(state.connected,false,'local Port.disconnect needs its own state retirement');
  timers.at(-1)();await until(()=>ports.length===4);
  ports.at(-1).onMessage.emit({v:1,type:'incompatible',expectedVersion:'1.0.1'});
  await tick(10);state=null;chrome.runtime.onMessage.callbacks.at(-1)({op:'status'},null,x=>{state=x});await until(()=>state);
  assert.equal(state.connected,false);assert.match(state.error,/Обновите расширение/);assert.equal(creates,2);
 }finally{globalThis.setTimeout=oldSet;globalThis.clearTimeout=oldClear;delete globalThis.chrome;delete globalThis.indexedDB;IDBObjectStore.prototype.add=oldAdd;db.close()}
});
