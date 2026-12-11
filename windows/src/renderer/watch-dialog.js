// Shared, renderer-only UI. All transport, identity and file access stay in main.
import { readInvite, detectInvite, formatInvite, formatCode, humanMessage, INVITE_EXAMPLE } from '../core/watch-invite.js';

export function mediaSummary(media, { quality = true } = {}) {
  if (!media) return '';
  const parts = media.kind === 'catalog'
    ? [media.year, ...(media.folderTitles ?? []), media.voiceTitle, quality && media.qualityHeight ? `${media.qualityHeight}p` : '']
    : ['файл на компьютере'];
  return parts.filter(value => value !== '' && value != null).join(' · ');
}

/** One-line partner presence for the header/gear menu; '' when nothing to say. */
export function presenceText(s) {
  const p = s?.partner;
  if (p?.saved) {
    const name = p.hostName || 'Собеседник';
    if (p.online) return `Вместе с ${name}`;
    if (!p.active) return `${name}: отключено`;
    if (p.connecting && !p.failures) return `Подключаемся к ${name}…`;
    return `${name} не в сети`;
  }
  if (s?.status === 'connected') return 'В комнате';
  if (s?.status === 'reconnecting') return 'Связь потеряна';
  if (s?.status === 'connecting') return 'Подключаемся…';
  return '';
}

export function installWatchDialog(api, opener, { presence = null } = {}) {
  const dialog = document.createElement('dialog');
  dialog.className = 'watch-dialog';
  dialog.setAttribute('aria-labelledby', 'watch-dialog-title');
  dialog.innerHTML = `
    <div class="watch-heading"><h2 id="watch-dialog-title">Смотреть вместе</h2><button type="button" data-close>Закрыть</button></div>
    <form data-connect novalidate>
      <p class="watch-lead">Вставьте приглашение с Mac: «Смотреть вместе» → «Пригласить собеседника» → «Скопировать приглашение».</p>
      <label>Ваше имя <input name="name" type="text" autocomplete="nickname" maxlength="80" placeholder="Как вас увидит собеседник"></label>
      <label>Приглашение <input name="invite" type="text" autocomplete="off" spellcheck="false" maxlength="2200" placeholder="${INVITE_EXAMPLE}"></label>
      <p class="watch-field-error" data-form-error role="alert" hidden></p>
      <div class="watch-actions submit"><p class="watch-hint">Оба компьютера должны быть в одной сети Tailscale.</p><button type="submit" class="primary" data-join>Подключиться</button></div>
      <details data-advanced>
        <summary>Дополнительно</summary>
        <p class="watch-hint">Внешний сервер (wss://) или своя комната на этом компьютере.</p>
        <label>Адрес сервера <input name="endpoint" type="text" autocomplete="off" spellcheck="false" maxlength="2200" placeholder="wss://example.com"></label>
        <label>Код комнаты <input name="code" type="text" autocomplete="off" spellcheck="false" maxlength="2200" placeholder="XXXX-XXXX-XXXX"></label>
        <div class="watch-actions"><button type="button" data-code-join>Подключиться по коду</button><button type="button" data-create>Создать комнату</button></div>
      </details>
    </form>
    <section data-partner hidden>
      <p class="watch-presence"><strong data-partner-name></strong> <span data-partner-state></span></p>
      <p class="watch-hint" data-partner-hint hidden></p>
      <p data-partner-media></p>
      <div class="watch-actions"><button type="button" data-reconnect hidden>Подключиться сейчас</button><button type="button" data-disconnect hidden>Отключиться</button><button type="button" data-forget>Забыть собеседника</button></div>
    </section>
    <section data-room hidden>
      <div class="watch-actions"><span class="watch-code" data-code></span><button type="button" data-copy>Скопировать код</button></div>
      <ul data-peers></ul><p data-media></p>
      <button type="button" data-local hidden>Выбрать свою копию файла…</button>
      <p class="watch-hint" data-local-hint hidden>Сам файл не передаётся. Нужна копия с тем же содержимым и длительностью.</p>
      <div class="watch-actions"><button type="button" data-share hidden>Показать текущее видео обоим</button><button type="button" data-leave>Выйти</button><button type="button" data-end hidden>Закрыть комнату</button></div>
    </section>
    <p class="watch-note" data-note hidden></p>
    <p class="watch-error" data-error role="alert" hidden></p>`;
  document.body.append(dialog);
  const get = name => dialog.querySelector(`[data-${name}]`);
  const form = get('connect');
  const field = name => form.elements[name];
  let current = { status: 'idle' }, busy = false, localError = '', formError = '';

  function render() {
    const s = current, p = s.partner ?? {};
    const inRoom = ['connected', 'reconnecting'].includes(s.status);
    const partnerMode = Boolean(p.saved);
    const connecting = s.status === 'connecting' && !partnerMode;
    form.hidden = partnerMode || inRoom;
    get('partner').hidden = !partnerMode;
    get('room').hidden = partnerMode || !inRoom;
    // Partner view.
    const name = p.hostName || 'Собеседник';
    get('partner-name').textContent = name;
    get('partner-state').textContent = p.online ? '· в сети' : !p.active ? '· отключено'
      : p.connecting && !p.failures ? '· подключаемся…' : '· не в сети';
    const offline = p.active && !p.online && (p.failures > 0 || ['error', 'closed'].includes(s.status));
    get('partner-hint').hidden = !offline;
    get('partner-hint').textContent = p.errorCode === 'not_found'
      ? `Приглашение больше не действует. Попросите ${name} скопировать новое и вставьте его после «Забыть собеседника».`
      : p.errorCode === 'full' ? `К ${name} уже подключён другой собеседник. Повторим автоматически.`
        : `Не удаётся подключиться к ${name}. Проверьте, что Tailscale включён на обоих компьютерах. Повторим автоматически.`;
    get('partner-media').textContent = !p.online ? '' : s.media
      ? `Сейчас: «${s.media.title}»${mediaSummary(s.media) ? ' · ' + mediaSummary(s.media) : ''}`
      : `${name} пока ничего не показывает.`;
    get('partner-media').hidden = !get('partner-media').textContent;
    get('reconnect').hidden = p.online || (p.active && p.connecting && !p.failures);
    get('reconnect').textContent = p.active ? 'Повторить сейчас' : 'Подключиться';
    get('disconnect').hidden = !p.active;
    // Room view (external server / own room).
    const formatted = formatCode(s.code);
    get('code').textContent = formatted;
    get('peers').replaceChildren(...(s.peers ?? []).map(peer => {
      const li = document.createElement('li');
      li.textContent = `${peer.name}${peer.isHost ? ' (создатель)' : ''}: ${!peer.connected ? 'нет связи' : peer.buffering ? 'загружается' : peer.ready ? 'готов' : 'не готов'}`;
      return li;
    }));
    if ((s.peers?.length ?? 0) < 2) {
      const li = document.createElement('li'); li.textContent = 'Ожидаем второго участника'; get('peers').append(li);
    }
    get('media').textContent = s.media ? `«${s.media.title}»${mediaSummary(s.media) ? ' · ' + mediaSummary(s.media) : ''}`
      : 'Видео ещё не выбрано. Создатель может открыть его и показать обоим.';
    get('share').hidden = false;
    get('end').hidden = !s.isHost;
    get('share').title = s.currentTitle ? `Текущее видео: ${s.currentTitle}` : 'Сначала откройте видео в плеере';
    get('local').hidden = get('local-hint').hidden = s.media?.kind !== 'local';
    // Messages: never raw transport/IPC text.
    get('form-error').textContent = formError;
    get('form-error').hidden = !formError;
    const sessionError = !partnerMode && ['error', 'closed'].includes(s.status) ? s.error : '';
    const message = [localError, sessionError, !s.offer && inRoom ? s.sourceError : ''].filter(Boolean).map(m => humanMessage(m)).join('\n');
    get('error').textContent = message;
    get('error').hidden = !message;
    get('note').textContent = p.note ?? '';
    get('note').hidden = !p.note;
    for (const button of dialog.querySelectorAll('button:not([data-close])')) button.disabled = busy;
    for (const name of ['share', 'end', 'local']) get(name).disabled = busy || s.status !== 'connected';
    get('join').disabled = get('code-join').disabled = get('create').disabled = busy || connecting;
    get('join').textContent = connecting ? 'Подключаемся…' : 'Подключиться';
    const text = presenceText(s);
    opener.title = text || 'Смотреть вместе';
    if (presence) { presence.textContent = text; presence.hidden = !text; presence.dataset.state = p.saved ? (p.online ? 'online' : 'offline') : s.status; }
  }
  async function run(fn) {
    if (busy) return;
    busy = true; localError = ''; render();
    try { await fn(); } catch (error) { localError = humanMessage(error); }
    finally { busy = false; render(); }
  }
  function requireName() {
    const name = field('name').value.trim();
    if (!name) { field('name').focus(); throw Error('Введите своё имя — его увидит собеседник'); }
    return name;
  }
  function applyInvite(invite) {
    field('invite').value = formatInvite(invite);
    field('endpoint').value = invite.endpoint;
    field('code').value = formatCode(invite.code);
    formError = '';
  }
  // Paste anywhere: a complete invitation is recognised and spread into the right fields.
  // Single-line inputs would silently drop the newline between address and code.
  for (const input of form.querySelectorAll('input')) {
    input.addEventListener('paste', event => {
      const value = event.clipboardData?.getData('text');
      if (!value) return;
      const invite = detectInvite(value);
      if (invite) { event.preventDefault(); applyInvite(invite); localError = ''; render(); return; }
      if (/\s/.test(value.trim())) {
        event.preventDefault();
        const text = value.replace(/\s+/g, ' ').trim();
        const start = input.selectionStart ?? input.value.length, end = input.selectionEnd ?? start;
        input.value = input.value.slice(0, start) + text + input.value.slice(end);
      }
    });
    input.addEventListener('input', () => { if (formError) { formError = ''; render(); } });
  }
  field('invite').addEventListener('change', () => {
    try { applyInvite(readInvite(field('invite').value)); } catch { /* reported on submit */ }
    render();
  });
  form.onsubmit = event => {
    event.preventDefault();
    run(async () => {
      formError = '';
      const name = requireName();
      let invite;
      try { invite = readInvite(field('invite').value); }
      catch (error) { formError = error.message; field('invite').focus(); return; }
      applyInvite(invite);
      await api.watchJoin({ name, invite: field('invite').value });
    });
  };
  function advanced(create) {
    run(async () => {
      formError = '';
      const name = requireName();
      for (const input of [field('endpoint'), field('code')]) {
        const invite = detectInvite(input.value);
        if (invite) applyInvite(invite);
      }
      const endpoint = field('endpoint').value.trim();
      if (!endpoint) { field('endpoint').focus(); throw Error('Введите адрес сервера'); }
      const code = field('code').value.trim();
      if (!create && !code) { field('code').focus(); throw Error('Введите код комнаты'); }
      await api.watchConnect({ endpoint, name, ...(create ? {} : { code }) });
      field('code').value = ''; // Room codes never go to localStorage.
    });
  }
  get('code-join').onclick = () => advanced(false);
  get('create').onclick = () => advanced(true);
  get('close').onclick = () => dialog.close();
  get('copy').onclick = () => run(() => navigator.clipboard.writeText(get('code').textContent));
  get('leave').onclick = () => run(() => api.watchLeave());
  get('end').onclick = () => run(() => api.watchClose());
  get('share').onclick = () => run(() => api.watchShare());
  get('local').onclick = () => run(() => api.watchLocal());
  get('reconnect').onclick = () => run(() => api.watchReconnect());
  get('disconnect').onclick = () => run(() => api.watchLeave());
  get('forget').onclick = () => run(() => api.watchForget());
  function update(s) {
    current = s;
    if (!field('name').value) field('name').value = s.preferences?.name ?? '';
    if (!field('endpoint').value && s.preferences?.endpoint && !/^ws:/.test(s.preferences.endpoint)) field('endpoint').value = s.preferences.endpoint;
    render();
  }
  const open = () => { localError = ''; formError = ''; api.watchDialogOpened?.().catch(() => {}); render(); if (!dialog.open) dialog.showModal(); };
  opener.onclick = open;
  const unsubscribe = api.subscribe(value => { if (value.watch) update(value.watch); });
  api.watchState().then(update).catch(error => { localError = humanMessage(error); render(); });
  window.addEventListener('beforeunload', unsubscribe, { once: true });
  return { update, dialog, open };
}
