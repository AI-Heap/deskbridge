import {test} from 'node:test';
import assert from 'node:assert/strict';
import {attach,detachAll,hasAttachment} from '../../browser-extension/debugger.js';
import {runGoal} from '../../browser-extension/goal.js';
import fs from 'node:fs';
test('Stop while debugger attach is pending releases the late transport only',async()=>{
 let resolve,detaches=0;
 globalThis.chrome={debugger:{attach:()=>new Promise(r=>{resolve=r}),detach:async()=>{detaches++}}};
 const authority={active:true};const pending=attach(23,authority);
 while(!resolve)await new Promise(r=>setImmediate(r));authority.active=false;const cleanup=detachAll();resolve();
 await assert.rejects(pending,/authority_ended/);await cleanup;assert.equal(detaches,1);assert.equal(hasAttachment(23),false);
 delete globalThis.chrome;
});
test('lost acknowledgement after click remains uncertain even if own page cleanup succeeds',async()=>{
 const plan=JSON.parse(fs.readFileSync('docs/examples/iana-browser-plan.json'));let url='about:blank',closed=0;
 globalThis.chrome={tabs:{query:async()=>[{id:1}],create:async()=>({id:2}),remove:async()=>{closed++}},debugger:{attach:async()=>{},detach:async()=>{},sendCommand:async(_t,method,p)=>{
  if(method==='Page.navigate'){url=p.url;return {}}
  if(method==='Runtime.evaluate'){
   if(p.expression.includes('state:document.readyState'))return {result:{value:{url,state:'complete'}}};
   if(p.expression.includes('e.click()'))throw Error('response_lost_after_dispatch');
  }return {};
 }}};
 try{const result=await runGoal(plan,{active:true});assert.equal(result.ok,false);assert.equal(result.unknownOutcome,true);assert.equal(result.cleanupComplete,true);assert.equal(closed,1)}finally{delete globalThis.chrome}
});

test('goal cleanup never repeats a close or claims an unconfirmed outcome', async t => {
  const plan = JSON.parse(fs.readFileSync('docs/examples/iana-browser-plan.json'));
  for (const failure of ['create', 'close', 'verify+close', 'verify']) {
    await t.test(failure, async () => {
      const authority = {active:true};
      const removed = [];
      let url;
      globalThis.chrome = {
        tabs: {
          query: async () => [{id:1}],
          create: async () => {
            if (failure === 'create') throw Error('create_response_lost');
            return {id:42};
          },
          remove: async id => {
            removed.push(id);
            if (failure.endsWith('close')) throw Error('close_response_lost');
          }
        },
        debugger: {
          attach: async () => {}, detach: async () => {},
          sendCommand: async (_target, method, params) => {
            if (method === 'Page.navigate') url = params.url;
            if (method !== 'Runtime.evaluate') return {};
            if (params.expression.includes('document.readyState'))
              return {result:{value:{url,state:'complete'}}};
            if (params.expression.includes('e.click()')) {
              url = plan.steps[1].url;
              return {result:{value:{ok:true}}};
            }
            return {result:{value:!failure.startsWith('verify')}};
          }
        }
      };
      try {
        const result = await runGoal(plan, authority);
        assert.equal(result.ok, false);
        assert.equal(result.error, failure.startsWith('verify') ? 'heading_mismatch' : failure+'_response_lost');
        assert.deepEqual(removed, failure === 'create' ? [] : [42]);
        assert.equal(result.cleanupComplete, failure === 'verify');
        assert.equal(result.unknownOutcome, failure !== 'verify');
      } finally {
        await detachAll(authority);
        delete globalThis.chrome;
      }
    });
  }
});
