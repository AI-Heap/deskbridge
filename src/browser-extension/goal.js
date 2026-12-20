import {plan as validatePlan} from './protocol.js';
import {attach,detach,ownerInventory,createClaimedTab} from './debugger.js';

// One whole task runs beside the browser, not one WAN/model call per click.
export async function runGoal(raw, authority, progress = () => {}) {
  const plan = validatePlan(raw), started = Date.now();
  const initial = await ownerInventory();
  const ownerIds = new Set(initial.map(t => t.id));
  let created, attached = false, failure;
  let mutationUncertain = false;
  const steps = [];
  const check = () => {
    if (!authority.active) throw Error('authority_ended');
    if (Date.now() - started >= plan.timeoutMs) throw Error('goal_timeout');
  };
  async function cdp(method, params = {}) {
    check();
    const result = await chrome.debugger.sendCommand({tabId: created}, method, params);
    check(); return result;
  }
  async function evaluate(expression) {
    const r = await cdp('Runtime.evaluate', {expression, returnByValue: true, awaitPromise: false});
    if (r.exceptionDetails || !r.result || r.result.subtype === 'error') throw Error('page_evaluation_failed');
    return r.result.value;
  }
  async function ready(expected) {
    while (true) {
      check();
      const state = await evaluate('({url:location.href,state:document.readyState})');
      const url = new URL(state.url);
      if (state.url !== 'about:blank' && !plan.allowedOrigins.includes(url.origin)) throw Error('unexpected_origin');
      // Wait for the required document, not unrelated images/tracking requests.
      // The next operation still verifies its exact visible link/heading.
      if (state.url === expected && ['interactive','complete'].includes(state.state)) return;
      await new Promise(resolve => setTimeout(resolve, 100));
    }
  }
  try {
    check();
    mutationUncertain = true;
    const tab = await createClaimedTab({url: 'about:blank', active: false},authority);
    if (!Number.isInteger(tab.id) || tab.id < 0) throw Error('invalid_tab');
    if (ownerIds.has(tab.id)) throw Error('owned_tab_collision');
    created = tab.id;
    mutationUncertain = false;
    progress({phase: 'created', tabId: created});
    check();
    await attach(created,authority); attached = true; check();
    await cdp('Page.enable');
    mutationUncertain = true;await cdp('Page.navigate', {url: plan.steps[0].url});
    await ready(plan.steps[0].url);mutationUncertain = false;steps.push({index: 0, op: 'open', verified: true,elapsedMs:Date.now()-started});
    for (let i = 1; i < plan.steps.length; i++) {
      const stepStarted=Date.now();
      const step = plan.steps[i];
      if (step.op === 'clickLink') {
        // Fresh observation, unique exact accessible label and exact URL. No saved selector/index.
        const expression = `(() => {const wanted=${JSON.stringify(step)};const visible=e=>e.getClientRects().length&&getComputedStyle(e).visibility!=='hidden';const links=[...document.querySelectorAll('a[href]')].filter(e=>visible(e)&&(e.getAttribute('aria-label')||e.innerText).trim()===wanted.name&&e.href===wanted.url);if(links.length!==1)return {ok:false};const e=links[0];e.click();return {ok:true}})()`;
        mutationUncertain = true;
        if (!(await evaluate(expression))?.ok) {mutationUncertain = false;throw Error('link_not_unique');}
        await ready(step.url);mutationUncertain = false;
      } else {
        await ready(step.url);
        const heading = await evaluate(`(() => {const wanted=${JSON.stringify(step.heading)};return [...document.querySelectorAll('h1,h2,h3,h4,h5,h6,[role="heading"]')].some(e=>e.getClientRects().length&&getComputedStyle(e).visibility!=='hidden'&&(e.getAttribute('aria-label')||e.innerText).trim()===wanted)})()`);
        if (heading !== true) throw Error('heading_mismatch');
      }
      steps.push({index: i, op: step.op, verified: true,elapsedMs:Date.now()-stepStarted});
    }
  } catch (error) {
    failure = error?.message || 'goal_failed';
  }

  // One cleanup path. A rejected remove may already have closed the tab.
  // Keep the primary error and never repeat a mutation to find out.
  let cleanupComplete = created === undefined && !mutationUncertain;
  let closePending = false;
  if (created !== undefined) {
    try {
      check();
      if (attached) {
        await detach(created, authority);
        check();
      }
      closePending = true;
      await chrome.tabs.remove(created);
      closePending = false;
      cleanupComplete = true;
      check();
    } catch (error) {
      failure ??= error?.message || 'cleanup_failed';
    }
  }
  if (!failure) {
    try {
      const final = await chrome.tabs.query({});
      check();
      const finalIds = new Set(final.map(t => t.id));
      if ([...ownerIds].some(id => !finalIds.has(id))) throw Error('owner_tabs_changed');
      return {ok: true, steps, createdTab: created, initialPageCount: initial.length,
        finalPageCount: final.length, preservedOwnerTargets: true, cleanupComplete, elapsedMs: Date.now() - started};
    } catch (error) {
      failure = error?.message || 'goal_failed';
    }
  }
  return {ok: false, error: String(failure).slice(0, 120), steps,
    createdTab: created, cleanupComplete, unknownOutcome: mutationUncertain || closePending || !authority.active,
    elapsedMs: Date.now() - started};
}
