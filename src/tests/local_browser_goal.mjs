import assert from 'node:assert/strict';
import {EventEmitter} from 'node:events';
import {runPublicGoal,examplePlan,validatePlan,describeGoalFailure,temporaryInventoryError} from '../scripts/local-browser/goal.mjs';
import {publicAddress,checkedURL,checkPublicNavigation} from '../scripts/local-browser/public-policy.mjs';
for(const ip of ['127.0.0.1','10.1.2.3','169.254.1.2','100.64.1.1','192.168.1.1','172.31.1.1','192.0.2.1','198.18.0.1','203.0.113.1','224.1.1.1','::1','::ffff:8.8.8.8','fc00::1','2001:db8::1','2002:0808:0808::1'])assert.equal(publicAddress(ip),false,ip);
for(const ip of ['8.8.8.8','1.1.1.1','2606:4700:4700::1111','2001:4860:4860::8888'])assert.equal(publicAddress(ip),true,ip);
for(const url of ['http://example.com','https://127.0.0.1','https://example.com:444/','https://u:p@example.com/','https://evil.invalid/'])assert.throws(()=>checkedURL(url,examplePlan.allowedOrigins));
await assert.rejects(checkPublicNavigation('https://www.iana.org',examplePlan.allowedOrigins,{resolve:async()=>[{address:'127.0.0.1',family:4}]}),/public_dns_denied/);
assert.throws(()=>validatePlan({...examplePlan,steps:[{op:'evaluate',script:'1'}]}));
console.log('PASS public origin/address/DNS policy, no arbitrary eval plan');

const temporaryInventory='cdpSession.send: Protocol error (Target.getTargets): Target identities are unavailable';
function fake({partial=false,cancelClick=false,failAction=false,failCleanup=false,transient=0,ownerChange=false,cancelInventory=false,failInitial=false}={}) {
  const abort=new AbortController(),events=[],pages=new Map();let sequence=0,enumerations=0;
  const context={pages:()=>[...pages.values()],newCDPSession:async page=>({send:async(method,params)=>{
    events.push(method);if(method==='Target.getTargetInfo')return{targetInfo:{targetId:page.id}};return{};},detach:async()=>events.push('detach')}),
    newPage:async()=>{events.push('create');return page(`owned-${++sequence}`)}};
  const page=id=>{
    const p=new EventEmitter();p.id=id;p.current='about:blank';p.context=()=>context;p.url=()=>p.current;
    p.mainFrame=()=>p;p.routeWebSocket=async()=>{};p.route=async(_,handler)=>{p.routeHandler=handler};p.setDefaultTimeout=()=>{};p.setDefaultNavigationTimeout=()=>{};
    p.goto=async url=>{events.push('navigate');if(failAction)throw new Error('original_navigation_failure');await p.routeHandler({request:()=>({method:()=> 'GET',url:()=>url,isNavigationRequest:()=>true,frame:()=>p}),continue:async()=>{p.current=url},abort:async()=>{}});};
    p.locator=()=>({ariaSnapshot:async()=>{events.push('observe');return '- link "Domains"\n- heading "Domain Name Services"'}});
    p.getByRole=(role,{name})=>({count:async()=>1,isVisible:async()=>true,isEnabled:async()=>true,getAttribute:async attr=>attr==='href'?examplePlan.steps[1].url:null,
      click:async()=>{assert.equal(events.at(-1),'observe');events.push('click');if(cancelClick){abort.abort();events.push('STOP');return;}p.current=examplePlan.steps[1].url;}});
    p.waitForURL=async()=>{events.push('waitURL')};p.close=async()=>{events.push(`close:${id}`);pages.delete(id)};pages.set(id,p);return p;
  };
  page('owner-A');page('owner-B');
  const root={send:async()=>{
    events.push('enumerate');++enumerations;
    if(enumerations===1&&failInitial)throw new Error(temporaryInventory);
    if(enumerations===3&&failCleanup)throw new Error('preservation_failure');
    if(enumerations>=3&&enumerations<3+transient) {
      if(cancelInventory)setTimeout(()=>{abort.abort();events.push('STOP');},20);
      throw new Error(temporaryInventory);
    }
    if(enumerations>=3&&ownerChange){pages.delete('owner-A');page('owner-replacement');}
    return{targetInfos:[...[...pages.keys()].map(targetId=>({targetId,type:'page'})),...(partial?[{targetId:'missing-owner',type:'page'}]:[])]};
  },detach:async()=>{events.push('root-detach');if(failCleanup)throw new Error('root_detach_failure')}};
  return{abort,events,pages,browser:{contexts:()=>[context],newBrowserCDPSession:async()=>root}};
}
for(const mode of ['normal','partial','stop']) {
  const f=fake({partial:mode==='partial',cancelClick:mode==='stop'});
  const run=runPublicGoal({browser:f.browser,plan:examplePlan,signal:f.abort.signal,closeTransport:()=>f.abort.abort(),checkNavigation:async raw=>checkedURL(raw,examplePlan.allowedOrigins)});
  if(mode==='normal') {const result=await run;assert.equal(result.preservedOwnerTargets,true);assert.equal(result.cleanupComplete,true);assert.deepEqual([...f.pages.keys()],['owner-A','owner-B']);assert.equal(f.events.filter(e=>e==='click').length,1);}
  else {await assert.rejects(run);assert(f.pages.has('owner-A')&&f.pages.has('owner-B'));if(mode==='partial')assert(!f.events.includes('create'));else assert.equal(f.events.at(-1),'STOP','No CDP/cleanup after explicit stop');}
  console.log(`PASS goal ${mode}: full identity, fresh observation, own-tab cleanup, no replay`);
}

// A failed cleanup must not replace the action failure / stage / owned target.
const masked=fake({failAction:true,failCleanup:true});
await assert.rejects(runPublicGoal({browser:masked.browser,plan:examplePlan,signal:masked.abort.signal,closeTransport:()=>masked.abort.abort(),checkNavigation:async raw=>checkedURL(raw,examplePlan.allowedOrigins)}),error=>{
  assert.equal(error.message,'original_navigation_failure');assert.equal(error.goalStage,'step_0_open');assert.equal(error.ownedTarget,'owned-1');
  assert.deepEqual(error.cleanupStages,['preservation','root_detach']);return true;
});
assert.deepEqual([...masked.pages.keys()],['owner-A','owner-B']);
console.log('PASS preservation/detach errors retain original action failure, stage and owned target');

for(const prefix of ['', 'send: ', 'cdpSession.send: '])assert(temporaryInventoryError(new Error(prefix+'Protocol error (Target.getTargets): Target identities are unavailable')));
for(const message of ['send: Protocol error (Target.closeTarget): Target identities are unavailable','send: Protocol error (Target.getTargets): Access denied','Target identities are unavailable'])assert(!temporaryInventoryError(new Error(message)));
for(const [mode,options,reads] of [
  ['transient',{transient:2},5],['persistent',{transient:99},5],
  ['owner-change',{transient:1,ownerChange:true},4],['cancel-wait',{transient:1,cancelInventory:true},3],
  ['initial',{failInitial:true},1],
]) {
  const f=fake(options);
  const run=runPublicGoal({browser:f.browser,plan:examplePlan,signal:f.abort.signal,closeTransport:()=>f.abort.abort(),checkNavigation:async raw=>checkedURL(raw,examplePlan.allowedOrigins)});
  if(mode==='transient') {
    const result=await run;assert.equal(result.preservedOwnerTargets,true);assert.deepEqual([...f.pages.keys()],['owner-A','owner-B']);
  } else await assert.rejects(run,error=>{
    if(mode==='persistent')assert.equal(error.message,temporaryInventory);
    if(mode==='owner-change')assert.equal(error.message,'owner_targets_changed');
    assert.equal(error.goalStage,mode==='initial'?'identity_initial':'preservation');return true;
  });
  assert.equal(f.events.filter(e=>e==='enumerate').length,reads);
  for(const action of ['create','navigate','click','close:owned-1'])assert.equal(f.events.filter(e=>e===action).length,mode==='initial'?0:1,`${mode}: never replay ${action}`);
  if(mode==='cancel-wait')assert.equal(f.events.at(-1),'STOP','No CDP/cleanup after abort during inventory wait');
  console.log(`PASS inventory ${mode}: bounded full reads, exact set, no action replay`);
}

const diagnostic=new Error('browserContext.newPage: Protocol error (Target.createTarget): net::ERR_BLOCKED_BY_CLIENT https://private.invalid/private-text');
diagnostic.name='TimeoutError';diagnostic.goalStage='identity_created';
const receipt=describeGoalFailure(diagnostic);
assert.equal(receipt.stage,'identity_created');assert.equal(receipt.protocolMethod,'Target.createTarget');
assert.equal(receipt.networkError,'ERR_BLOCKED_BY_CLIENT');assert.equal(receipt.errorType,'TimeoutError');
assert(!JSON.stringify(receipt).includes('private'));assert(!JSON.stringify(receipt).includes('https:'));
console.log('PASS bounded stage/protocol/timeout/network receipt excludes raw URLs and error text');
