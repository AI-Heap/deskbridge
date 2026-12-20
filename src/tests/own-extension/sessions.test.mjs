import {test} from 'node:test';
import assert from 'node:assert/strict';
import {IDBFactory} from 'fake-indexeddb';
import fs from 'node:fs';
import {setTimeout as tick} from 'node:timers/promises';
class Event {listeners=[];addListener(f){this.listeners.push(f)}emit(x){for(const f of this.listeners)f(x)}}
const clone=x=>JSON.parse(JSON.stringify(x));
async function until(f){for(let i=0;i<1000;i++){if(f())return;await tick(1)}throw Error('wait_timeout');}
const sid=n=>`00000000-0000-4000-8000-${String(n).padStart(12,'0')}`;
const plan=JSON.parse(fs.readFileSync(new URL('../../docs/examples/iana-browser-plan.json',import.meta.url)));
// Execute the real worker with synthetic browser APIs and durable IndexedDB.
test('production worker isolates overlapping sessions, late callbacks, claims, receipts and legacy peers',async()=>{
 let data={},ports=[],nextTab=10,createGate,attachGate,waiters=new Map(),detachLog=[],removeLog=[],navigation=new Map(),createdCount=0,goalWaiters;
 const tabs=new Map([[1,{id:1,url:'https://owner.example',title:'owner'}]]);
 const oldTimeout=globalThis.setTimeout;const reconnects=[];
 globalThis.setTimeout=(fn,ms,...args)=>ms>=400?(reconnects.push(fn),reconnects.length):oldTimeout(fn,ms,...args);
 globalThis.indexedDB=new IDBFactory();
 globalThis.chrome={storage:{local:{get:async()=>clone(data),set:async x=>Object.assign(data,clone(x))}},
  runtime:{getManifest:()=>({version:'1.0.0'}),onMessage:new Event(),connectNative(){const p={sent:[],onMessage:new Event(),onDisconnect:new Event(),postMessage(x){this.sent.push(clone(x))},disconnect(){this.closed=true}};ports.push(p);return p}},
  action:{setBadgeText:async()=>{}},alarms:{create:async()=>{},onAlarm:new Event()},
  tabs:{query:async()=>[...tabs.values()].map(clone),get:async id=>tabs.get(id),
   create:async options=>{const tab={id:++nextTab,url:options.url};tabs.set(tab.id,tab);createdCount++;if(createGate){const gate=createGate;createGate=null;await gate.promise;}return clone(tab)},
   remove:async id=>{removeLog.push(id);tabs.delete(id)}},
  debugger:{onDetach:new Event(),attach:async ({tabId})=>{if(attachGate){const gate=attachGate;attachGate=null;await gate.promise;}},
   detach:async ({tabId})=>{detachLog.push(tabId);chrome.debugger.onDetach.emit({tabId});},
   sendCommand:async ({tabId},method,p)=>{
    if(method==='Runtime.evaluate'&&p.expression==='WAIT')return await new Promise(resolve=>waiters.set(tabId,resolve));
    if(method==='Page.enable'&&goalWaiters)await new Promise(resolve=>goalWaiters.push(resolve));
    if(method==='Page.navigate'){navigation.set(tabId,p.url);return {}};
    if(method==='Runtime.evaluate'){
     if(p.expression.includes('state:document.readyState'))return {result:{value:{url:navigation.get(tabId),state:'complete'}}};
     if(p.expression.includes('e.click()')){navigation.set(tabId,plan.steps[1].url);return {result:{value:{ok:true}}}};
     return {result:{value:true}};
    }return {};
   }}
 };
 const gate=()=>{let resolve;const promise=new Promise(r=>resolve=r);return {promise,resolve}};
 try{
  await import('../../browser-extension/background.js?sessions-fixture');await until(()=>ports.length===1);let p=ports[0];
  assert.deepEqual(p.sent[0].capabilities,['sessions-v1']);p.onMessage.emit({v:1,type:'welcome',browser:'chrome',capabilities:['sessions-v1']});
  let serial=0;const result=(id,peer=p)=>peer.sent.findLast(x=>x.type==='result'&&x.id===id)?.result;
  function dispatch(session,body,id=`c${++serial}`){p.onMessage.emit({v:1,type:'command',session,id,...body});return id;}
  async function run(session,body,id){const before=p.sent.length;const key=dispatch(session,body,id);await until(()=>p.sent.slice(before).some(x=>x.type==='result'&&x.id===key));return result(key);}
  const A=sid(1),B=sid(2),C=sid(3),D=sid(4);
  // Revocation may arrive before the first command for this session.
  p.onMessage.emit({v:1,type:'revoke',session:sid(90)});
  assert.equal((await run(sid(90),{op:'tabs'})).error,'authority_ended');
  const a=(await run(A,{op:'createTab',url:'https://a.example'})).tabId,b=(await run(B,{op:'createTab',url:'https://b.example'})).tabId;
  await run(A,{op:'attach',tabId:a});await run(B,{op:'attach',tabId:b});
  const wa=dispatch(A,{op:'cdp',tabId:a,method:'Runtime.evaluate',params:{expression:'WAIT'}},'waitA');
  const wb=dispatch(B,{op:'cdp',tabId:b,method:'Runtime.evaluate',params:{expression:'WAIT'}},'waitB');
  await until(()=>waiters.size===2); // Barrier proves neither waits for the other's WAN/CDP completion.
  assert.equal((await run(A,{op:'tabs'},'busy')).error,'session_busy');
  p.onMessage.emit({v:1,type:'revoke',session:A});waiters.get(a)({result:{value:1}});await until(()=>result(wa));
  assert.equal(result(wa).error,'authority_ended');assert.equal(result(wb),undefined);assert(!detachLog.includes(b));
  waiters.get(b)({result:{value:2}});await until(()=>result(wb));assert.equal(result(wb).ok,true);
  assert.equal((await run(B,{op:'tabs'},'busy')).ok,true,'busy rejection is not journaled');
  assert.equal((await run(B,{op:'detach',tabId:b})).ok,true);
  assert.equal((await run(C,{op:'closeTab',tabId:b})).error,'tab_owned','detach preserves ownership');
  assert.equal((await run(C,{op:'attach',tabId:1})).ok,true);
  const contested=dispatch(D,{op:'attach',tabId:1});await until(()=>result(contested));assert.equal(result(contested).error,'tab_owned');
  // A is revoked; the next free scope fills the fourth slot. A fifth is refused.
  assert.equal((await run(sid(8),{op:'tabs'})).ok,true);
  assert.equal((await run(sid(9),{op:'tabs'})).error,'session_limit');
  p.onMessage.emit({v:1,type:'revoke',session:sid(8)});
  // Timeout/cancel scoped to B, C continues. Wrong-session cancel cannot cancel C.
  await run(B,{op:'attach',tabId:b});const cb=dispatch(B,{op:'cdp',tabId:b,method:'Runtime.evaluate',params:{expression:'WAIT'}},'cancelB');
  const cc=dispatch(C,{op:'cdp',tabId:1,method:'Runtime.evaluate',params:{expression:'WAIT'}},'surviveC');await until(()=>waiters.has(1));
  p.onMessage.emit({v:1,type:'cancel',id:cc,session:B});p.onMessage.emit({v:1,type:'cancel',id:cb,session:B});
  waiters.get(b)({});await until(()=>result(cb));assert.equal(result(cb).error,'authority_ended');assert.equal(result(cc),undefined);
  waiters.get(1)({});await until(()=>result(cc));assert.equal(result(cc).ok,true);
  p.onMessage.emit({v:1,type:'revoke',session:C});await tick(5);
  // Late attach remains claimed until its old transport has safely detached.
  attachGate=gate();const late=attachGate;const pending=dispatch(D,{op:'attach',tabId:1},'lateAttach');await until(()=>!attachGate);
  p.onMessage.emit({v:1,type:'revoke',session:D});assert.equal((await run(sid(5),{op:'attach',tabId:1})).error,'tab_owned');
  late.resolve();await until(()=>result(pending));await tick(5);assert.equal((await run(sid(5),{op:'attach',tabId:1})).ok,true);
  assert.equal((await run(sid(5),{op:'detach',tabId:1})).ok,true);
  p.onMessage.emit({v:1,type:'revoke',session:sid(5)});await tick(5);
  // A create promise already inserted its tab. B's owner inventory waits for
  // create+claim, so A's normal goal cleanup cannot masquerade as owner-tab loss.
  goalWaiters=[];createGate=gate();const creating=createGate;const g1=dispatch(sid(6),{op:'goal',plan},'goal1');await until(()=>!createGate);
  const g2=dispatch(sid(7),{op:'goal',plan},'goal2');await tick(5);assert.equal(createdCount,3);creating.resolve();
  await until(()=>goalWaiters.length===2);const releaseGoals=goalWaiters;goalWaiters=null;for(const release of releaseGoals)release();
  await until(()=>result(g1)&&result(g2));assert.equal(result(g1).ok,true);assert.equal(result(g2).ok,true);assert(tabs.has(1));
  const before=createdCount;dispatch(sid(6),{op:'goal',plan},'goal1');await until(()=>p.sent.filter(x=>x.id==='goal1'&&x.type==='result').length===2);assert.equal(createdCount,before);
  assert.equal((await run(sid(7),{op:'goal',plan},'goal1')).error,'id_conflict');
  p.onMessage.emit({v:1,type:'revoke',session:sid(6)});p.onMessage.emit({v:1,type:'revoke',session:sid(7)});await tick(5);
  goalWaiters=[];const timeoutGoal=dispatch(sid(10),{op:'goal',plan:{...plan,timeoutMs:1000}},'timeoutGoal');
  const continuingGoal=dispatch(sid(11),{op:'goal',plan},'continuingGoal');await until(()=>goalWaiters.length===2);
  const timedWaiters=goalWaiters;goalWaiters=null;const originalNow=Date.now;Date.now=()=>originalNow()+2000;
  try{for(const release of timedWaiters)release();await until(()=>result(timeoutGoal)&&result(continuingGoal));}
  finally{Date.now=originalNow;}
  assert.equal(result(timeoutGoal).error,'goal_timeout');assert.equal(result(continuingGoal).ok,true,'goal timeout leaves sibling running');
  p.onMessage.emit({v:1,type:'revoke',session:sid(10)});p.onMessage.emit({v:1,type:'revoke',session:sid(11)});
  // Global disconnect detaches affected profile only and fences late work.
  p.onDisconnect.emit();await tick(5);assert.equal(p.closed,true);reconnects.at(-1)();await until(()=>ports.length===2);p=ports[1];
  p.onMessage.emit({v:1,type:'welcome',browser:'chrome'}); // old native ignores capabilities.
  assert.equal((await run(undefined,{op:'tabs'},'legacy1')).ok,true);
  assert.equal((await run(sid(9),{op:'tabs'},'legacy-invalid')).error,'invalid_command');
  const legacyTab=(await run(undefined,{op:'createTab',url:'https://legacy.example'},'legacy-create')).tabId;
  attachGate=gate();const legacyLate=attachGate;const legacyPending=dispatch(undefined,{op:'attach',tabId:legacyTab},'legacy-pending');await until(()=>!attachGate);
  p.onMessage.emit({v:1,type:'revoke'});
  assert.equal((await run(undefined,{op:'tabs'},'legacy-busy')).error,'session_busy');legacyLate.resolve();await until(()=>result(legacyPending));await tick(5);
  assert.equal((await run(undefined,{op:'tabs'},'legacy-next')).ok,true,'same socket can start a fresh legacy lifetime');
  p.onMessage.emit({v:1,type:'revoke'});await tick(5);assert.equal((await run(undefined,{op:'tabs'},'legacy-after-revoke')).ok,true);
 }finally{globalThis.setTimeout=oldTimeout;delete globalThis.chrome;delete globalThis.indexedDB;}
});
