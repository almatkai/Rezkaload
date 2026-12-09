// Shared, renderer-only UI. All transport, identity and file access stay in main.
import { parseInvite } from '../core/watch-protocol.js';
export function installWatchDialog(api, opener) {
  const dialog = document.createElement('dialog');
  dialog.className = 'watch-dialog';
  dialog.setAttribute('aria-label', 'Смотреть вместе');
  dialog.innerHTML = `
    <div class="watch-heading"><h2>Смотреть вместе</h2><button type="button" data-close>Закрыть</button></div>
    <p data-status role="status"></p><p data-error role="alert" hidden></p>
    <form data-connect>
      <label>Приглашение или адрес <input name="endpoint" type="text" autocomplete="off" spellcheck="false" required maxlength="2200" placeholder="Вставьте приглашение с Mac или адрес сервера"></label>
      <label>Ваше имя <input name="name" type="text" autocomplete="nickname" required maxlength="80"></label>
      <button type="submit">Создать комнату</button>
      <label>Код комнаты <input name="code" type="text" autocomplete="off" spellcheck="false" maxlength="16" placeholder="XXXX-XXXX-XXXX"></label>
      <button type="button" data-join>Подключиться</button>
    </form>
    <section data-room hidden>
      <div class="watch-actions"><strong data-code></strong><button type="button" data-copy>Скопировать</button></div>
      <ul data-peers></ul><p data-media></p>
      <button type="button" data-local hidden>Выбрать свою копию файла…</button>
      <p data-local-hint hidden>Сам файл не передаётся. Нужна копия с тем же содержимым и длительностью.</p>
      <div class="watch-actions"><button type="button" data-share hidden>Показать текущее видео обоим</button><button type="button" data-leave>Выйти</button><button type="button" data-end hidden>Закрыть комнату</button></div>
    </section>`;
  document.body.append(dialog);
  const connection = document.getElementById('watch-status') ? null : document.createElement('span');
  if (connection) {
    connection.className = 'watch-connection'; connection.setAttribute('role', 'status'); connection.hidden = true;
    opener.after(connection);
  }
  const get = name => dialog.querySelector(`[data-${name}]`);
  const form = get('connect');
  let current = { status: 'idle' }, busy = false, localError = '';
  const statusText = { idle: 'Создайте комнату или подключитесь по коду.', connecting: 'Подключаемся…', connected: 'Вы в комнате', reconnecting: 'Связь потеряна — пытаемся восстановить соединение…', closed: 'Комната закрыта', error: 'Нет связи с комнатой' };
  function render() {
    const s = current;
    const joined = ['connected', 'reconnecting'].includes(s.status);
    get('status').textContent = statusText[s.status] ?? '';
    const message = [localError, s.error, s.sourceError].filter(Boolean).join('\n');
    get('error').textContent = message;
    get('error').hidden = !message;
    form.hidden = joined;
    get('room').hidden = !joined;
    get('code').textContent = (s.code ?? '').match(/.{1,4}/g)?.join('-') ?? '';
    get('peers').replaceChildren(...(s.peers ?? []).map(peer => {
      const li = document.createElement('li');
      li.textContent = `${peer.name}${peer.isHost ? ' (создатель)' : ''}: ${!peer.connected ? 'Связь потеряна' : peer.buffering ? 'Буферизация' : peer.ready ? 'Готов' : 'Не готов'}`;
      return li;
    }));
    if ((s.peers?.length ?? 0) < 2) {
      const li = document.createElement('li'); li.textContent = 'Ожидаем второго участника'; get('peers').append(li);
    }
    get('media').textContent = s.media ? [s.media.title, ...(s.media.folderTitles ?? []), s.media.voiceTitle].filter(Boolean).join(' — ') : 'Видео ещё не выбрано. Создатель может открыть его и показать обоим.';
    get('share').hidden = get('end').hidden = !s.isHost;
    get('share').title = s.currentTitle ? `Текущее видео: ${s.currentTitle}` : 'Сначала откройте видео в плеере';
    get('local').hidden = get('local-hint').hidden = s.media?.kind !== 'local';
    for (const button of dialog.querySelectorAll('button')) button.disabled = busy;
    for (const name of ['share', 'end', 'local']) get(name).disabled = busy || s.status !== 'connected';
    for (const button of form.querySelectorAll('button')) button.disabled = busy || s.status === 'connecting';
    opener.title = s.status === 'reconnecting' ? 'Связь потеряна' : 'Смотреть вместе';
    if (connection) { connection.hidden = s.status !== 'reconnecting'; connection.textContent = 'Связь потеряна'; }
  }
  async function run(fn) {
    if (busy) return;
    busy = true; localError = ''; render();
    try { await fn(); } catch (error) { localError = error?.message ?? String(error); }
    finally { busy = false; render(); }
  }
  const connect = join => run(async () => {
    if (!form.reportValidity()) return;
    const invite = parseInvite(form.elements.endpoint.value);
    applyInvite(invite);
    const code = form.elements.code.value.trim();
    if (join && !code) throw Error('Введите код комнаты');
    await api.watchConnect({ endpoint: invite.endpoint, name: form.elements.name.value.trim(), ...(join ? {code} : {}) });
    form.elements.code.value = ''; // Room codes never go to localStorage.
  });
  function applyInvite(invite) {
    form.elements.endpoint.value = invite.endpoint;
    if (invite.code) form.elements.code.value = invite.code.match(/.{4}/g).join('-');
  }
  // Read clipboard text before a single-line input removes embedded newlines.
  form.elements.endpoint.addEventListener('paste', event => {
    const value = event.clipboardData?.getData('text');
    if (!value) return;
    event.preventDefault();
    try { applyInvite(parseInvite(value)); localError = ''; }
    catch { form.elements.endpoint.value = value.replace(/\s+/g, ' ').trim(); localError = 'Не удалось разобрать приглашение. Проверьте адрес и код комнаты.'; }
    render();
  });
  form.elements.endpoint.addEventListener('change', () => {
    try { applyInvite(parseInvite(form.elements.endpoint.value)); localError = ''; }
    catch { /* Submit shows validation without interrupting typing. */ }
    render();
  });
  form.onsubmit = event => { event.preventDefault(); connect(false); };
  get('join').onclick = () => connect(true);
  get('close').onclick = () => dialog.close();
  get('copy').onclick = () => run(() => navigator.clipboard.writeText(get('code').textContent));
  get('leave').onclick = () => run(() => api.watchLeave());
  get('end').onclick = () => run(() => api.watchClose());
  get('share').onclick = () => run(() => api.watchShare());
  get('local').onclick = () => run(() => api.watchLocal());
  function update(s) {
    current = s;
    if (!form.elements.endpoint.value) form.elements.endpoint.value = s.preferences?.endpoint ?? '';
    if (!form.elements.name.value) form.elements.name.value = s.preferences?.name ?? '';
    render();
  }
  opener.onclick = () => { localError = ''; render(); if (!dialog.open) dialog.showModal(); };
  const unsubscribe = api.subscribe(value => { if (value.watch) update(value.watch); });
  api.watchState().then(update).catch(error => { localError = error.message; render(); });
  window.addEventListener('beforeunload', unsubscribe, { once: true });
  return { update, dialog };
}
