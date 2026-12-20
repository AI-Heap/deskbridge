// Claims survive detach and are released only when the owning session ends.
// Keep a closing claim until late attach/detach completes: another session must
// never inherit a target that an old completion can still detach.
const claims = new Map();
let inventoryQueue = Promise.resolve();
function inventoryWork(fn) {
  const next = inventoryQueue.then(fn);inventoryQueue = next.catch(()=>{});return next;
}
export async function settledClaims() {await inventoryQueue;}
export function ownerInventory() {
  return inventoryWork(async () => (await chrome.tabs.query({})).filter(t=>!claims.has(t.id)));
}
export function createClaimedTab(options, authority) {
  return inventoryWork(async () => {
    if (!authority.active) throw Error('authority_ended');
    const tab = await chrome.tabs.create(options);
    // Creation may finish after revocation. Return its identity for an honest
    // uncertain receipt, but never grant that ended authority further actions.
    if (authority.active) claim(tab.id,authority);
    return tab;
  });
}
const scopeOf = authority => authority.scope || authority;
export function isClaimed(id) {return claims.has(id);}
export function claim(id, authority) {
  if (!authority.active) throw Error('authority_ended');
  const scope = scopeOf(authority), old = claims.get(id);
  if (old && old.scope !== scope) throw Error('tab_owned');
  if (old?.closing) throw Error('authority_ended');
  if (old) return old;
  const entry = {scope, attached:false, pending:Promise.resolve(), closing:false};
  claims.set(id, entry); return entry;
}
export function hasAttachment(id, authority) {
  const entry = claims.get(id);
  return !!entry?.attached && (!authority || entry.scope === scopeOf(authority));
}
export function forgetAttachment(id) {
  const entry = claims.get(id);
  if (!entry?.attached) return false;
  entry.attached = false;
  return entry.scope;
}
export async function detach(id, authority) {
  const entry = claims.get(id);
  if (!entry || authority && entry.scope !== scopeOf(authority)) throw Error('tab_not_owned');
  // Expected onDetach events see attached=false before the browser callback.
  const work = entry.pending.then(async () => {
    if (!entry.attached) return;
    entry.attached = false;
    await chrome.debugger.detach({tabId:id});
  });
  entry.pending = work.catch(() => {});
  await work;
}
export async function attach(id, authority) {
  await settledClaims();
  const entry = claim(id, authority);
  const work = entry.pending.then(async () => {
    if (!authority.active || entry.closing) throw Error('authority_ended');
    if (entry.attached) return;
    await chrome.debugger.attach({tabId:id}, '1.3');
    entry.attached = true;
    if (!authority.active || entry.closing) {
      entry.attached = false;
      try {await chrome.debugger.detach({tabId:id});} catch {}
      throw Error('authority_ended');
    }
  });
  entry.pending = work.catch(() => {});
  await work;
}
export async function detachAll(scope) {
  const owned = [...claims].filter(([,e]) => !scope || e.scope === scope);
  for (const [,entry] of owned) entry.closing = true;
  await Promise.all(owned.map(async ([id,entry]) => {
    try {await detach(id, entry.scope);} catch {}
    if (claims.get(id) === entry) claims.delete(id);
  }));
}
