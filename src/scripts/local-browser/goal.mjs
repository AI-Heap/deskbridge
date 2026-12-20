import {checkedURL, checkPublicNavigation} from './public-policy.mjs';
import {setTimeout as delay} from 'node:timers/promises';

export const examplePlan = {version:1,allowedOrigins:['https://www.iana.org'],timeoutMs:60000,steps:[
  {op:'open',url:'https://www.iana.org/domains/reserved'},
  {op:'clickLink',name:'Domains',url:'https://www.iana.org/domains'},
  {op:'verify',url:'https://www.iana.org/domains',heading:'Domain Name Services'},
]};
export function validatePlan(plan) {
  const exact=(value,keys)=>value && typeof value==='object' && Object.keys(value).every(k=>keys.includes(k));
  if(!exact(plan,['version','allowedOrigins','timeoutMs','steps']) || plan.version!==1 || !Array.isArray(plan.allowedOrigins) || !plan.allowedOrigins.length || plan.allowedOrigins.length>4 ||
    !Number.isInteger(plan.timeoutMs) || plan.timeoutMs<1000 || plan.timeoutMs>120000 || !Array.isArray(plan.steps) || plan.steps.length<2 || plan.steps.length>8) throw new Error('invalid_plan');
  for(const origin of plan.allowedOrigins) if(checkedURL(origin,plan.allowedOrigins).origin!==origin) throw new Error('invalid_origin');
  for(const [i,step] of plan.steps.entries()) {
    if(!exact(step,['op','url','name','heading']) || !['open','clickLink','verify'].includes(step.op) || (step.op==='open')!==(i===0)) throw new Error('invalid_step');
    if(step.url!==undefined)checkedURL(step.url,plan.allowedOrigins);
    if(step.op==='open' && typeof step.url!=='string')throw new Error('invalid_open');
    if(step.op==='clickLink' && (typeof step.name!=='string'||!step.name.length||step.name.length>120)) throw new Error('invalid_link');
    if(step.op==='verify' && (typeof step.heading!=='string'||!step.heading.length||step.heading.length>160)) throw new Error('invalid_heading');
  }
  if(plan.steps.at(-1).op!=='verify') throw new Error('final_verification_required');
  return plan;
}
// Bounded diagnostic receipt only: never serialize raw errors, URLs or page text.
export function describeGoalFailure(error,aborted=false) {
  const message=String(error?.message??'');
  const code=/^[a-z_]+$/.test(message)?message:/target identities|Target.getTargets/i.test(message)?'target_identities_unavailable':'browser_operation_failed';
  const protocol=message.match(/Protocol error \(((?:Target|Page|Runtime|Network|DOM|Browser|Accessibility|Fetch|Emulation|Log|Inspector)\.[A-Za-z]{1,64})\)/)?.[1];
  const network=message.match(/\bnet::(ERR_[A-Z0-9_]{1,64})\b/)?.[1];
  return {ok:false,error:aborted?'cancelled_or_policy':code,unknownOutcome:true,cleanupComplete:false,
    stage:error?.goalStage??'connect',createdTarget:error?.ownedTarget??null,
    cleanupStages:Array.isArray(error?.cleanupStages)?error.cleanupStages.filter(s=>['identity_detach','own_tab_close','preservation','root_detach'].includes(s)).slice(0,4):[],
    ...(protocol?{protocolMethod:protocol}:{}),...(network?{networkError:network}:{}),
    ...(error?.name==='TimeoutError'?{errorType:'TimeoutError'}:{})};
}
// Public Playwright uses `send:` on Bun and may use `cdpSession.send:` elsewhere.
// Match only the exact read-only relay error, independently of that API label.
export function temporaryInventoryError(error) {
  return /^(?:(?:cdpSession\.)?send: )?Protocol error \(Target\.getTargets\): Target identities are unavailable$/.test(String(error?.message??'').split('\n')[0]);
}
// Full native page enumeration and exact Playwright identity mapping, not a
// filtered list of only convenient tabs. Failure is surfaced before any new tab.
async function identities(browser, root, check) {
  check(); const {targetInfos}=await root.send('Target.getTargets'); check();
  if(!Array.isArray(targetInfos)) throw new Error('target_identities_unavailable');
  const targets=targetInfos.filter(t=>t.type==='page'), ids=new Set(targets.map(t=>t.targetId));
  const pages=browser.contexts().flatMap(c=>c.pages());
  if(ids.size!==targets.length||pages.length!==targets.length) throw new Error('target_identities_unavailable');
  const mapped=new Map();
  for(const page of pages) {
    check(); const cdp=await page.context().newCDPSession(page);
    let identityError;
    try { const {targetInfo}=await cdp.send('Target.getTargetInfo'); check();
      if(!ids.has(targetInfo?.targetId)||mapped.has(targetInfo.targetId)) throw new Error('target_identities_unavailable');
      mapped.set(targetInfo.targetId,page);
    } catch(error) {identityError=error;throw error;} finally {
      if(!check.aborted())try{await cdp.detach();}catch(error){if(!identityError)throw error;identityError.cleanupStages=['identity_detach'];}
    }
  }
  return mapped;
}
export async function runPublicGoal({browser,plan,signal,closeTransport,progress=()=>{},checkNavigation=checkPublicNavigation}) {
  validatePlan(plan);
  const check=()=>signal.throwIfAborted(); check.aborted=()=>signal.aborted;
  const started=Date.now(), steps=[]; let stage='identity_initial', root, initial, owned, ownedId, cleanupComplete=false, success=false;
  let policyFailure=false, failure;const cleanupStages=[];
  const retainFailure=(error,errorStage)=>{
    if(!failure){failure=error instanceof Error?error:new Error('browser_operation_failed');failure.goalStage=errorStage;failure.ownedTarget=ownedId;}
  };
  const cleanupFailure=(error,errorStage)=>{cleanupStages.push(errorStage);retainFailure(error,errorStage);};
  const failPolicy=()=>{policyFailure=true;closeTransport();};
  try {
    check(); root=await browser.newBrowserCDPSession(); initial=await identities(browser,root,check);
    const contexts=browser.contexts(); if(contexts.length!==1)throw new Error('ambiguous_browser_context');
    check();stage='create'; owned=await contexts[0].newPage(); check();
    stage='identity_created';const after=await identities(browser,root,check);
    const added=[...after.keys()].filter(id=>!initial.has(id));
    if(added.length!==1||after.get(added[0])!==owned||[...initial.keys()].some(id=>!after.has(id)))throw new Error('target_identity_changed');
    ownedId=added[0];progress({phase:'created',targetId:ownedId});
    if(typeof owned.locator('body').ariaSnapshot!=='function')throw new Error('playwright_capability_missing');
    check(); await owned.route('**/*',async route=>{
      try {
        check(); const request=route.request();
        // Ordinary Chrome response/session/JS: no proxy, CSP, cookie edits or
        // service-worker changes. Only document navigation is scope-checked.
        if(request.isNavigationRequest()) {
          if(request.method()!=='GET')throw new Error('public_method_denied');
          await checkNavigation(request.url(),plan.allowedOrigins,{signal});
        }
        check(); await route.continue();
      } catch { if(!signal.aborted){try{await route.abort();}catch{} failPolicy();} }
    });
    owned.on('download',failPolicy); owned.on('popup',failPolicy);
    owned.setDefaultTimeout(5000); owned.setDefaultNavigationTimeout(10000);
    let observedDestination;
    for(const [index,step] of plan.steps.entries()) {
      check(); if(policyFailure)throw new Error('public_policy_failed'); stage=`step_${index}_${step.op}`; progress({phase:step.op,index});
      if(step.op==='open') {await checkNavigation(step.url,plan.allowedOrigins,{signal});check();await owned.goto(step.url,{waitUntil:'domcontentloaded'});}
      else {
        // Fresh DOM/ARIA observation immediately before every role action.
        const snapshot=await owned.locator('body').ariaSnapshot({timeout:5000}); check();
        if(snapshot.length>65536)throw new Error('observation_limit');
        if(step.op==='clickLink') {
          const link=owned.getByRole('link',{name:step.name,exact:true});
          if(await link.count()!==1||!await link.isVisible()||!await link.isEnabled())throw new Error('observed_link_unavailable');
          const href=await link.getAttribute('href'), target=await link.getAttribute('target');
          if(!href||target&&target!=='_self')throw new Error('observed_link_mismatch');
          observedDestination=new URL(href,owned.url()).href;
          if(step.url!==undefined&&observedDestination!==step.url)throw new Error('observed_link_mismatch');
          await checkNavigation(observedDestination,plan.allowedOrigins,{signal});check();await link.click({timeout:5000});check();
          await owned.waitForURL(observedDestination,{waitUntil:'domcontentloaded',timeout:10000});
        } else {
          const heading=owned.getByRole('heading',{name:step.heading,exact:true});
          if(owned.url()!==(step.url??observedDestination??plan.steps[0].url)||await heading.count()!==1||!await heading.isVisible())throw new Error('verification_failed');
        }
      }
      check();await checkNavigation(owned.url(),plan.allowedOrigins,{signal});check(); if(policyFailure)throw new Error('public_policy_failed');steps.push({index,op:step.op,verified:true});
    }
    success=true;
  } catch(error) {retainFailure(error,stage);} finally {
    // Keep the first failure and its stage/target. Cleanup must never disguise
    // an action failure as a connect failure or erase an already-created target.
    // Explicit Stop remains a hard boundary: NO cleanup CDP after abort.
    if(owned&&!signal.aborted&&!policyFailure) {
      try{await owned.close({runBeforeUnload:false});cleanupComplete=true;}
      catch(error){cleanupFailure(error,'own_tab_close');}
    }
    if(initial&&!signal.aborted&&!policyFailure) {
      try{
        // closeTab acknowledges chrome.tabs.remove before the extension's
        // debounced syncTabs publishes retirement. Only that exact temporary
        // root error after a confirmed own close permits fresh FULL reads.
        // Never replay actions, retry a mismatched set, or extend the goal deadline.
        for(let attempt=0;;attempt++) {
          let final;
          try {final=await identities(browser,root,check);} catch(error) {
            if(!cleanupComplete||!ownedId||!temporaryInventoryError(error)||attempt>=2)throw error;
            check();await delay(200*(attempt+1),undefined,{signal});check();continue;
          }
          if(final.size!==initial.size||[...initial.keys()].some(id=>!final.has(id)))throw new Error('owner_targets_changed');
          break;
        }
      }catch(error){cleanupFailure(error,'preservation');}
    }
    if(root&&!signal.aborted&&!policyFailure)try{await root.detach();}catch(error){cleanupFailure(error,'root_detach');}
  }
  if(failure){failure.cleanupStages=[...(failure.cleanupStages??[]),...cleanupStages];throw failure;}
  if(!success||!cleanupComplete)throw new Error('cleanup_incomplete');
  return {ok:true,steps,initialPageCount:initial.size,finalPageCount:initial.size,preservedOwnerTargets:true,cleanupComplete,createdTarget:ownedId,elapsedMs:Date.now()-started};
}
