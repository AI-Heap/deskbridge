// Own protocol. No OpenClaw, relay key, URL pairing or remote service.
export const HOST = '@@namespace@@.@@lower@@_browser';
export const VERSION = 1;
export const MAX_MESSAGE = 900_000;
export function command(value) {
  if (!value || value.v !== VERSION || typeof value.id !== 'string' ||
      !/^[a-zA-Z0-9._:-]{1,128}$/.test(value.id) || !['tabs', 'goal', 'createTab', 'closeTab', 'attach', 'detach', 'cdp'].includes(value.op)) throw Error('invalid_command');
  if (JSON.stringify(value).length > 16_000) throw Error('command_too_large');
  return value;
}
export function plan(value) {
  if (!value || value.version !== 1 || !Number.isInteger(value.timeoutMs) ||
      value.timeoutMs < 1000 || value.timeoutMs > 120000 || !Array.isArray(value.steps) ||
      value.steps.length < 2 || value.steps.length > 8 || !Array.isArray(value.allowedOrigins) ||
      value.allowedOrigins.length < 1 || value.allowedOrigins.length > 4) throw Error('invalid_plan');
  const origins = new Set(value.allowedOrigins);
  for (const origin of origins) { const u = new URL(origin); if (u.protocol !== 'https:' || u.origin !== origin || u.username || u.password) throw Error('invalid_origin'); }
  value.steps.forEach((step, i) => {
    const u = new URL(step.url);
    if (u.protocol !== 'https:' || !origins.has(u.origin) || u.username || u.password) throw Error('url_not_allowed');
    if (step.op !== (i === 0 ? 'open' : i === value.steps.length - 1 ? 'verify' : 'clickLink')) throw Error('invalid_step');
    if (step.op === 'clickLink' && (typeof step.name !== 'string' || !step.name || step.name.length > 200)) throw Error('invalid_link');
    if (step.op === 'verify' && (typeof step.heading !== 'string' || !step.heading || step.heading.length > 200)) throw Error('invalid_heading');
  });
  return value;
}
export function backoff(attempt, random = Math.random) {
  return Math.round(Math.min(30_000, 500 * 2 ** Math.min(attempt, 6)) * (0.8 + random() * 0.4));
}
