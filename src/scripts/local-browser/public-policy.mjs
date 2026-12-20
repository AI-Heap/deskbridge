// Exact public navigation scope for OUR new page; no browser response rewriting.
import { lookup } from 'node:dns/promises';
import { isIP } from 'node:net';

export function publicAddress(address) {
  if (isIP(address) === 4) {
    const [a,b,c] = address.split('.').map(Number);
    return !(a === 0 || a === 10 || a === 127 || a >= 224 || (a === 100 && b >= 64 && b <= 127) ||
      (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
      (a === 192 && (b === 168 || b === 0 || b === 88 && c === 99)) ||
      (a === 198 && (b === 18 || b === 19 || b === 51 && c === 100)) || (a === 203 && b === 0 && c === 113));
  }
  if (isIP(address) !== 6 || address.includes('.')) return false;
  const [left, right = ''] = address.toLowerCase().split('::');
  const l = left ? left.split(':') : [], r = right ? right.split(':') : [];
  const parts = [...l, ...Array(8-l.length-r.length).fill('0'), ...r].map(x => parseInt(x,16));
  return parts[0] >= 0x2000 && parts[0] <= 0x3fff && parts[0] !== 0x2002 &&
    !(parts[0] === 0x2001 && (parts[1] < 0x200 || parts[1] === 0xdb8)) && !(parts[0] === 0x3fff && parts[1] < 0x1000);
}
export function checkedURL(raw, origins) {
  const url = new URL(raw);
  if (url.protocol !== 'https:' || url.username || url.password || url.port || isIP(url.hostname) ||
      !origins.includes(url.origin) || !/^[a-z0-9.-]+$/.test(url.hostname) || url.hostname.endsWith('.')) throw new Error('public_url_denied');
  return url;
}
// Navigation policy only, not a network sandbox. Chrome loads the original
// response/session/JS. Public DNS is checked immediately before each intercepted
// document request and after navigation; it does not pin Chrome's DNS or govern
// subresources/service workers. Never claim protection from DNS rebinding.
export async function checkPublicNavigation(raw, origins, {signal, resolve = lookup} = {}) {
  const url = checkedURL(raw, origins); signal?.throwIfAborted();
  const addresses = await resolve(url.hostname, {all:true, verbatim:true}); signal?.throwIfAborted();
  if (!addresses.length || addresses.some(x => !publicAddress(x.address))) throw new Error('public_dns_denied');
  return url.href;
}
