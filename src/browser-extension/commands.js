// The native app owns the visible session and explicit chosen browser/profile.
// CDP is transport, not an extension-granted right to issue arbitrary commands.
import {attach,detach,detachAll,hasAttachment,claim,createClaimedTab,settledClaims} from './debugger.js';
export {detachAll};
function check(authority) { if (!authority.active) throw Error('authority_ended'); }
async function tab(id) {
  if (!Number.isInteger(id) || id < 0) throw Error('invalid_tab');
  const found = await chrome.tabs.get(id);
  if (!found || !/^https?:\/\//.test(found.url || '') && found.url !== 'about:blank') throw Error('restricted_tab');
  return found;
}
export async function execute(c, authority) {
  check(authority);
  if (c.op === 'tabs') return {ok: true, tabs: (await chrome.tabs.query({})).map(t => ({id:t.id,windowId:t.windowId,url:t.url,title:t.title}))};
  if (c.op === 'createTab') {
    const u = new URL(c.url);
    if (!['http:', 'https:'].includes(u.protocol) || u.username || u.password) throw Error('invalid_url');
    check(authority); const created = await createClaimedTab({url:u.href,active:false},authority);
    check(authority);return {ok:true,tabId:created.id};
  }
  await tab(c.tabId);await settledClaims();check(authority);claim(c.tabId,authority);
  if (c.op === 'closeTab') {if(hasAttachment(c.tabId,authority)){await detach(c.tabId,authority);check(authority);}await chrome.tabs.remove(c.tabId);check(authority);return {ok:true};}
  if (c.op === 'attach') {await attach(c.tabId,authority);check(authority);return {ok:true};}
  if (c.op === 'detach') {await detach(c.tabId,authority);check(authority);return {ok:true};}
  if (c.op !== 'cdp' || !hasAttachment(c.tabId,authority) ||
      typeof c.method !== 'string' || !/^(Page|Runtime|DOM|Input|Accessibility)\.[A-Za-z]+$/.test(c.method) ||
      c.params !== undefined && (!c.params || typeof c.params !== 'object' || Array.isArray(c.params))) throw Error('invalid_cdp');
  const result = await chrome.debugger.sendCommand({tabId:c.tabId},c.method,c.params || {});
  check(authority);return {ok:true,result};
}
