// Durable, indexed non-replay ledger. Never evict command IDs or payload hashes.
// The legacy storage.local journal stays intact as a rollback/recovery copy.
const RETIRED = {ok: false, error: 'receipt_retired', unknownOutcome: true};
const UNKNOWN = {ok: false, error: 'outcome_unknown', unknownOutcome: true};
const MARKER = 'commandJournalV2';
const request = r => new Promise((resolve, reject) => {
  r.onsuccess = () => resolve(r.result); r.onerror = () => reject(r.error);
});
function committed(tx) {
  return new Promise((resolve, reject) => {
    tx.oncomplete = resolve; tx.onabort = () => reject(tx.error || Error('journal_aborted'));
    tx.onerror = () => {}; // onabort is the final transaction outcome.
  });
}
function write(db, stores) { return db.transaction(stores, 'readwrite', {durability: 'strict'}); }
function cacheable(result) {
  return result && result.error !== 'receipt_retired' &&
    new TextEncoder().encode(JSON.stringify(result)).length <= 16_000;
}
export function createJournal({factory = globalThis.indexedDB, storage = chrome.storage.local,
  name = '@@lower@@-command-journal'} = {}) {
  let opening;
  async function open() {
    if (opening) return opening;
    opening = (async () => {
      const req = factory.open(name, 1);
      req.onupgradeneeded = () => {
        const records = req.result.createObjectStore('commands', {keyPath: 'id'});
        records.createIndex('cachedAt', 'cachedAt');
        req.result.createObjectStore('meta');
      };
      const db = await request(req);
      db.onversionchange = () => {db.close(); opening = undefined;};
      try {
        const saved = await storage.get(['journal', MARKER]);
        const tx = write(db, ['commands', 'meta']), done = committed(tx);
        let invalid;
        const marker = tx.objectStore('meta').get('legacy-import');
        marker.onsuccess = () => {
          if (marker.result) return;
          // Missing new DB after migration is NOT an empty, executable journal.
          if (saved[MARKER]) {invalid = Error('journal_missing'); tx.abort(); return;}
          try {
            const legacy = saved.journal || {};
            if (typeof legacy !== 'object' || Array.isArray(legacy)) throw Error('journal_invalid');
            const entries = Object.entries(legacy);
            const cached = new Set(entries.filter(([,v]) => v?.state === 'finished' && cacheable(v.result))
              .sort((a,b) => b[1].acceptedAt - a[1].acceptedAt).slice(0,64).map(([id]) => id));
            for (const [id, value] of entries) {
              if (!value || typeof value.hash !== 'string' || !Number.isFinite(value.acceptedAt) ||
                  !['running','finished'].includes(value.state)) throw Error('journal_invalid');
              const record = {...value, id};
              if (value.state === 'finished') {
                record.result = cached.has(id) ? value.result : RETIRED;
                if (cached.has(id)) record.cachedAt = value.acceptedAt;
              }
              tx.objectStore('commands').add(record);
            }
            tx.objectStore('meta').put({version:2, legacyCount:entries.length}, 'legacy-import');
          } catch (error) {invalid = error; tx.abort();}
        };
        try {await done;} catch (error) {throw invalid || error;}
        await storage.set({[MARKER]: {version:2}});
        return db;
      } catch (error) {db.close(); throw error;}
    })().catch(error => {opening = undefined; throw error;});
    return opening;
  }
  return {
    // A duplicate lookup and new acceptance share one transaction. No effect may
    // occur until its strict commit, even if the individual add() succeeded.
    async accept(id, hash, allowed) {
      const db = await open(), tx = write(db, ['commands']), done = committed(tx);
      const records = tx.objectStore('commands'); let result, error;
      const lookup = records.get(id);
      lookup.onsuccess = () => {
        const old = lookup.result;
        if (old) {result = old.hash === hash ? old.result || UNKNOWN : {ok:false,error:'id_conflict'}; return;}
        try {
          result = allowed();
          if (!result) records.add({id, hash, acceptedAt:Date.now(), state:'running'});
        } catch (failure) {error = failure; tx.abort();}
      };
      try {await done;} catch (failure) {throw error || failure;}
      return result;
    },
    async finish(id, hash, result) {
      const db = await open(), tx = write(db, ['commands']), done = committed(tx);
      const records = tx.objectStore('commands'), lookup = records.get(id);
      lookup.onsuccess = () => {
        const old = lookup.result;
        if (!old || old.hash !== hash) {tx.abort(); return;}
        const keep = cacheable(result), record = {...old, state:'finished', result:keep ? result : RETIRED};
        if (keep) record.cachedAt = Date.now(); else delete record.cachedAt;
        records.put(record);
        // Only the <=65 cached bodies are visited. All other IDs stay indexed.
        let count = 0;
        const cursor = records.index('cachedAt').openCursor(null, 'prev');
        cursor.onsuccess = () => {
          const c = cursor.result; if (!c) return;
          if (++count > 64) {const value = {...c.value, result:RETIRED}; delete value.cachedAt; c.update(value);}
          c.continue();
        };
      };
      await done;
    },
    async status() {
      const db = await open(), tx = db.transaction(['commands','meta']), done = committed(tx);
      const records = tx.objectStore('commands');
      const values = await Promise.all([request(records.count()), request(records.index('cachedAt').count()),
        request(tx.objectStore('meta').get('legacy-import'))]);
      await done;
      return {schema:2, entries:values[0], cachedReceipts:values[1], legacyCount:values[2].legacyCount};
    }
  };
}
