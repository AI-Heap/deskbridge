import {HOST, VERSION, MAX_MESSAGE, command, backoff} from './protocol.js';
import {runGoal} from './goal.js';
import {execute,detachAll} from './commands.js';
import {forgetAttachment} from './debugger.js';
import {createJournal} from './journal.js';
const ledger = createJournal();
let port, retry, attempt = 0, generation = 0, lastSeen = 0, negotiated = false;
const scopes = new Map(), active = new Map(), cancelledIds = new Set();
// Keep only live scopes in the capacity count, even on long-lived connections.
const revoked = new Set();
const LEGACY = 'legacy';
let state = {build:'journal3-sessions',connected:false,paused:false,browser:'',instance:'',error:''};
let journalQueue = Promise.resolve(), legacyCleanup = null;
function serial(fn) {const next=journalQueue.then(fn);journalQueue=next.catch(()=>{});return next;}
function send(message) {
  if (!port) throw Error('disconnected');
  let value={v:VERSION,...message};
  if (new TextEncoder().encode(JSON.stringify(value)).length>MAX_MESSAGE) {
    if(message.type!=='result')throw Error('message_too_large');
    value={v:VERSION,type:'result',id:message.id,...(message.session?{session:message.session}:{}),result:{ok:false,error:'result_too_large',unknownOutcome:true}};
  }
  port.postMessage(value);
}
async function badge(){await chrome.action.setBadgeText({text:state.paused?'Ⅱ':state.connected?'':'!'});}
async function digest(value){return [...new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(JSON.stringify(value))))].map(x=>x.toString(16).padStart(2,'0')).join('');}
const sessionValid = s => typeof s==='string' && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(s);
function end(key) {
  // A stop can precede the session's first command. Fence that UUID too.
  if (key !== LEGACY) revoked.add(key);
  const scope = scopes.get(key);
  if (!scope) return;
  scopes.delete(key);
  scope.active = false;
  const work = active.get(key);
  if (work) work.live = false;
  const cleanup = detachAll(scope);
  if (key === LEGACY) {
    legacyCleanup = cleanup;
    cleanup.then(() => { if (legacyCleanup === cleanup) legacyCleanup = null; });
  }
}
function endAll() {
  for (const key of scopes.keys()) end(key);
}
async function receive(raw,epoch){
  if(epoch!==generation||!raw||raw.v!==VERSION||JSON.stringify(raw).length>MAX_MESSAGE)return;
  lastSeen=Date.now();
  if(raw.type==='welcome'){
    if(state.connected)return;
    negotiated=Array.isArray(raw.capabilities)&&raw.capabilities.includes('sessions-v1');
    state.connected=true;state.browser=raw.browser;state.error='';attempt=0;await badge();return;
  }
  if(raw.type==='incompatible'){retirePort(port,'Обновите расширение на странице расширений браузера');return;}
  if(raw.type==='ping'){send({type:'pong'});return;}
  if(raw.type==='cancel'){
    if(negotiated&&!sessionValid(raw.session)||!negotiated&&raw.session!==undefined)return;
    const key=negotiated?raw.session:LEGACY;
    cancelledIds.add(key+':'+raw.id);
    const work=active.get(key);if(work?.id===raw.id){work.live=false;end(key);}return;
  }
  if(raw.type==='revoke'){
    if(raw.session===undefined)endAll();
    else if(negotiated&&sessionValid(raw.session))end(raw.session);
    return;
  }
  if(raw.type!=='command')return;
  const reply=result=>{if(port&&epoch===generation)send({type:'result',id:raw.id,...(negotiated?{session:raw.session}:{}),result});};
  let c;
  try {c=command(raw);if(negotiated?!sessionValid(c.session):c.session!==undefined)throw Error('session_required');}
  catch {reply({ok:false,error:'invalid_command'});return;}
  const key=negotiated?c.session:LEGACY;
  if (key === LEGACY && legacyCleanup && !active.has(key)) await legacyCleanup;
  if(epoch!==generation||!state.connected)return;
  // Reserve before hashing/IDB awaits. Same-session busy never returns a journal
  // receipt or starts a second action; unrelated sessions can execute concurrently.
  if(active.has(key)){reply({ok:false,error:'session_busy'});return;}
  let scope=scopes.get(key);
  if(revoked.has(key)){reply({ok:false,error:'authority_ended'});return;}
  if(!scope){
    if(scopes.size>=4){reply({ok:false,error:'session_limit'});return;}
    scope={session:key,active:true};scopes.set(key,scope);
  }
  const work={id:c.id,scope,live:true,epoch};active.set(key,work);
  const authority={scope,get active(){return work.live&&scope.active&&epoch===generation&&state.connected&&!state.paused&&!cancelledIds.has(key+':'+c.id);}};
  let hash;
  try{
    const {id:_id,type:_type,v:_v,...body}=c;hash=await digest(body);
    const decision=await serial(()=>ledger.accept(c.id,hash,()=>null));
    if(decision){reply(decision);return;}
    let result;
    try{
      if(!authority.active)throw Error('authority_ended');
      result=c.op!=='goal'?await execute(c,authority):await runGoal(c.plan,authority,progress=>{
        if(authority.active)send({type:'progress',id:c.id,...(negotiated?{session:c.session}:{}),progress});
      });
    }catch(error){result={ok:false,error:String(error.message).slice(0,120),unknownOutcome:true};}
    if(!authority.active)result={...result,ok:false,unknownOutcome:true,error:'authority_ended'};
    await serial(()=>ledger.finish(c.id,hash,result));reply(result);
  }finally{if(active.get(key)===work)active.delete(key);}
}
function reconnect(){if(retry)clearTimeout(retry);retry=setTimeout(connect,backoff(attempt++));}
function retirePort(p,reason='Агент недоступен — переподключаюсь',retryAfter=true){
  if(port!==p)return;
  generation++;endAll();port=null;state.connected=false;negotiated=false;state.error=reason;
  badge();try{p.disconnect();}catch{}
  if(!state.paused&&retryAfter)reconnect();
}
async function connect(){
  if(port||state.paused)return;
  const epoch=++generation;cancelledIds.clear();revoked.clear();scopes.clear();active.clear();
  try{
    const p=chrome.runtime.connectNative(HOST);port=p;lastSeen=Date.now();
    p.onMessage.addListener(raw=>{receive(raw,epoch).catch(()=>retirePort(p));});
    p.onDisconnect.addListener(()=>{void chrome.runtime.lastError;retirePort(p);});
    send({type:'hello',instance:state.instance,version:chrome.runtime.getManifest().version,capabilities:['sessions-v1']});
  }catch{if(port)retirePort(port);else{state.error='Локальное подключение недоступно';badge();reconnect();}}
}
chrome.runtime.onMessage.addListener((message,_sender,respond)=>{
  if(!['status','stop','pause','resume'].includes(message?.op))return;
  (async()=>{
    if(message.op==='stop'){endAll();if(port)send({type:'stop'});}
    if(message.op==='pause'){state.paused=true;if(port)retirePort(port);else endAll();await chrome.storage.local.set({paused:true});}
    if(message.op==='resume'){state.paused=false;await chrome.storage.local.set({paused:false});connect();}
    const journal=message.op==='status'?await serial(()=>ledger.status()):undefined;
    await badge();respond({...state,active:active.size>0,sessions:scopes.size,journal});
  })().catch(()=>respond({...state,active:active.size>0,error:'Не удалось открыть журнал команд'}));return true;
});
chrome.alarms.onAlarm.addListener(()=>{if(port&&Date.now()-lastSeen>45000)retirePort(port);if(!port)connect();});
chrome.debugger.onDetach?.addListener(source=>{
  const scope=forgetAttachment(source.tabId);if(!scope)return;
  end(scope.session);if(port)send({type:'stop',...(negotiated?{session:scope.session}:{})});
});
async function start(){
  const saved=await chrome.storage.local.get(['instance','paused']);state.instance=saved.instance||crypto.randomUUID();state.paused=saved.paused===true;
  if(!saved.instance)await chrome.storage.local.set({instance:state.instance});
  await chrome.alarms.create('@@lower@@-watchdog',{periodInMinutes:0.5});await badge();connect();
}
start().catch(()=>{state.error='Не удалось открыть локальное состояние';badge();});
