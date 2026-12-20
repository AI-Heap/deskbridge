let paused = false;
async function refresh(op = 'status') {
  const s = await chrome.runtime.sendMessage({op}); paused = s.paused;
  document.querySelector('#status').textContent = paused ? 'Приостановлено вами' : s.connected ? `Подключено · ${s.browser}${s.active ? ' · задача выполняется' : ''}` : s.error || 'Ожидаю локальный агент';
  document.querySelector('#toggle').textContent = paused ? 'Возобновить' : 'Приостановить';
}
document.querySelector('#stop').onclick = () => refresh('stop');
document.querySelector('#toggle').onclick = () => refresh(paused ? 'resume' : 'pause');
refresh();
